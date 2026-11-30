defmodule Arkab.Driver.DgtSerial do
  @moduledoc """
  One DGT board on its own serial port, speaking the published protocol
  (`Arkab.Dgt.Protocol`).

  ## What it does

  1. opens the port (9600 8N1) and asks who is on the line
     (`Arkab.Dgt.Loop`: the bus-mode byte and a ping to everybody, some
     2.3 seconds). **More than one board answers: the port is a loop.** A
     single-board command there is answered by every board at once and
     what arrives is no answer at all, so none is sent: the driver says
     `{:info, %{loop: addresses}}`, lets go of the port and looks again
     every `loop_retry_ms` (10 s). The site offers to read the port as a
     loop;
  2. one board, or none that knows the ping: "end bus mode", then reset,
     "your serial number", "your version", "the whole board", and "tell me
     every change" (update mode, with the clock when one is attached). The
     address the board answered the ping with goes out as `{:info,
     %{bus_address: n}}`: it is how the box knows this board again on a
     loop;
  3. keeps a picture of the board: the dump, then each field update applied
     to it - and reports the WHOLE picture to its owner on every change;
  4. every `resync_ms` (3 s) asks for the whole board again. That heals a
     field update lost on the line, and it is the heartbeat: a board that
     has sent no whole board for `timeout_ms` (10 s) is reported
     disconnected, the port is closed, and opening is retried every
     `retry_ms` (3 s) until the board is back. Three messages in a row that
     make no sense do the same - a second board plugged into the line later
     is found that way. A line that goes away (the port reports an error, a
     write fails, or the line's own process dies: a USB adapter pulled or
     wedged, `Arkab.Transport.Uart`) is `{:line_lost, %{why, detail}}` and
     a warning in the log as well, and is opened again after `retry_ms`,
     then twice and four times that while it keeps failing, until the
     board speaks.
  5. the first resync of each opening also asks for the board's memory
     (`ee_moves`, sent on as `{:history, events}`, see
     `Arkab.Dgt.Bus.history/1`): what it wrote down while nobody read it.
     A board that never answers it loses nothing but that.

  Apart from the question of step 1, which is asked and waited for, it
  never sleeps and never blocks: everything is a message.

  ## Options

  `:port` (required), `:owner`, `:id`; in `:options` (string keys, the
  board's JSON): `"clock"` - `false` to not ask for clock updates.
  `:transport` picks the line (default: by port name - a name starting with
  `FAKE` is a stand-in). `:debug` logs every byte in hex.

  There is no option for which side of the clock is White's, on purpose: the
  clock stands to the right of the board, and a clock that is turned round
  is reported as set up wrongly (`Arkab.Dgt.Protocol.reading/1`, and the
  start-position check of whoever reads the events).

  ## The clock

  A reading goes out as `{:clock, reading}`. A clock that is switched off or
  unplugged (the board says "no clock") goes out as `{:info, %{clock:
  false}}`, once, and its last reading must not be believed after that. A
  board that never had a clock says nothing about clocks at all.

  It met a real board on 2026-10-12 (serial 06310, firmware 1.9): the
  handshake, the dump, field updates and the clock are as written here. See
  `docs/real-board-2026-10-12.md`.
  """

  use GenServer

  @behaviour Arkab.Driver

  require Logger

  alias Arkab.{Driver, Transport}
  alias Arkab.Dgt.{Bus, Loop, Protocol}

  # The longest a memory is waited for: 16 kB, the most a message can say
  # it holds, takes 17 seconds at 9600 baud.
  @history_ms 20_000

  @impl Arkab.Driver
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    options = Keyword.get(opts, :options, %{})
    port = Keyword.fetch!(opts, :port)

    state = %{
      owner: Keyword.fetch!(opts, :owner),
      id: Keyword.fetch!(opts, :id),
      port: port,
      transport: Keyword.get(opts, :transport) || Transport.for_port(port),
      handle: nil,
      # The monitor on the line's process (`Transport.watch/1`).
      watch: nil,
      # Lines lost and opens failed since the board last spoke: how long
      # the next open waits (`Transport.retry_after/2`).
      failures: 0,
      buffer: <<>>,
      board: nil,
      connected?: false,
      last_dump: nil,
      last_rx: nil,
      # The board's memory: `:owed` from the handshake to the first resync,
      # which asks for it (the opening's bytes are pinned in the bridge
      # contract, and "nothing more until the first resync" is part of it).
      history: nil,
      # Until when it may still be on its way: one long message, during
      # which nothing else arrives.
      history_until: nil,
      # Messages that made no sense since the last whole board.
      noise: 0,
      clock?: options["clock"] != false,
      clock_seen?: nil,
      clock_asks: 0,
      # What the board has not told us about itself yet, and how often it
      # was asked.
      unknown: %{serial: 0, version: 0},
      debug?: Keyword.get(opts, :debug, false) or options["debug"] == true,
      resync_ms: Keyword.get(opts, :resync_ms, 3_000),
      timeout_ms: Keyword.get(opts, :timeout_ms, 10_000),
      retry_ms: Keyword.get(opts, :retry_ms, 3_000),
      loop_retry_ms: Keyword.get(opts, :loop_retry_ms, 10_000)
    }

    send(self(), :open)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:open, %{handle: nil} = state) do
    case state.transport.open(state.port, baud: Protocol.baud()) do
      {:ok, handle} ->
        state = %{
          state
          | handle: handle,
            watch: Transport.watch(handle),
            buffer: <<>>,
            board: nil,
            last_dump: now(),
            noise: 0,
            clock_seen?: nil,
            clock_asks: 0,
            unknown: %{serial: 0, version: 0}
        }

        # Who is on this line? A single-board command on a loop is answered
        # by every board at once, so that is asked first, in the one way a
        # loop can answer (`Arkab.Dgt.Loop`).
        case Loop.discover(state.transport, handle, trace: &trace(state, &1, &2)) do
          [_, _ | _] = addresses ->
            {:noreply, a_loop(state, addresses)}

          alone ->
            Driver.emit(
              state.owner,
              state.id,
              {:info, %{loop: nil, bus_address: List.first(alone)}}
            )

            # Back out of bus mode, and a pause: a command in the same
            # breath as a mode change is lost.
            write_bytes(state, Bus.command(:end_busmode, 0))
            Process.send_after(self(), :handshake, Loop.settle_ms())
            {:noreply, state}
        end

      {:error, reason} ->
        if state.debug?, do: Logger.info("board #{state.port}: cannot open: #{inspect(reason)}")
        Driver.emit(state.owner, state.id, {:info, %{error: inspect(reason)}})
        state = %{state | failures: state.failures + 1}
        Process.send_after(self(), :open, Transport.retry_after(state.retry_ms, state.failures))
        {:noreply, state}
    end
  end

  def handle_info(:handshake, %{handle: nil} = state), do: {:noreply, state}

  def handle_info(:handshake, state) do
    state =
      state
      |> write(:reset)
      |> write(:serial)
      |> write(:version)
      |> write(:board)
      |> write(if(state.clock?, do: :update_nice, else: :update_board))
      |> ask_clock()

    Process.send_after(self(), :resync, state.resync_ms)
    {:noreply, %{state | last_dump: now(), history: :owed}}
  end

  def handle_info(:open, state), do: {:noreply, state}

  def handle_info(:resync, %{handle: nil} = state), do: {:noreply, state}

  def handle_info(:resync, state) do
    cond do
      # No whole board for that long: nobody there, or nothing but noise.
      # While its memory comes in, a board that is still sending is there.
      now() - heard_at(state) > state.timeout_ms ->
        {:noreply, drop(state, :timeout)}

      # Messages that are no messages, again and again: more than one board
      # may be speaking. Opening the port again finds out.
      state.noise >= 3 ->
        {:noreply, drop(state, :garbled)}

      true ->
        Process.send_after(self(), :resync, state.resync_ms)
        {:noreply, state |> write(:board) |> ask_clock() |> ask_unknown() |> ask_history()}
    end
  end

  # The line's own process died: the adapter was pulled or hung, or the
  # serial library gave up on it (`Arkab.Transport.Uart`).
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{watch: ref} = state),
    do: {:noreply, lost(%{state | watch: nil}, Transport.exit_reason(reason))}

  def handle_info(message, state) do
    case state.transport.message(message) do
      {:data, bytes} -> {:noreply, received(state, bytes)}
      {:error, reason} -> {:noreply, lost(state, reason)}
      nil -> {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, %{handle: handle, transport: transport}) when handle != nil do
    transport.close(handle)
  catch
    # A transport that went away under us is closed already.
    :exit, _gone -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # --- bytes in ----------------------------------------------------------------

  defp received(state, bytes) do
    if state.debug?,
      do: Logger.info("board #{state.port} rx #{Base.encode16(bytes, case: :lower)}")

    Driver.emit(state.owner, state.id, {:raw, :rx, bytes})

    {messages, rest} = Protocol.parse(state.buffer <> bytes)
    state = %{state | buffer: rest, last_rx: now()}

    state =
      if Enum.any?(messages, &(not match?({:unknown, _, _}, &1))) and not state.connected? do
        Driver.emit(state.owner, state.id, :connected)
        %{state | connected?: true, failures: 0}
      else
        state
      end

    Enum.reduce(messages, state, &message/2)
  end

  defp message({:board, squares}, state) do
    Driver.emit(state.owner, state.id, {:poll, :ok})
    position(%{state | last_dump: now(), noise: 0}, squares)
  end

  defp message({:unknown, _id, _data}, state), do: %{state | noise: state.noise + 1}

  # Its memory: sent on as it is, for whoever keeps the game.
  defp message({:ee_moves, data}, state) do
    Driver.emit(state.owner, state.id, {:history, Bus.history(data)})
    %{state | history_until: nil}
  end

  # Its memory, cut short on the line: let go of. The moves it is making now
  # still come in; only what it did while nobody listened stays unread.
  defp message({:ee_moves_cut, received}, state) do
    Logger.warning(
      "board #{state.port}: its memory was cut short after #{received} bytes; left unread"
    )

    %{state | history_until: nil}
  end

  # A change to a board we have not seen whole: ask for the whole of it.
  defp message({:field, _square, _piece}, %{board: nil} = state), do: write(state, :board)

  defp message({:field, square, piece}, state),
    do: position(state, put_elem(state.board, square, piece))

  defp message({:clock, clock}, state) do
    case Protocol.reading(clock) do
      nil ->
        if state.clock_seen? != false,
          do: Driver.emit(state.owner, state.id, {:info, %{clock: false}})

        %{state | clock_seen?: false}

      reading ->
        Driver.emit(state.owner, state.id, {:clock, reading})

        if clock.battery_low?,
          do: Driver.emit(state.owner, state.id, {:info, %{clock_battery_low: true}})

        %{state | clock_seen?: true}
    end
  end

  defp message({kind, _} = other, state) when kind in [:serial, :version] do
    message_info(other, %{state | unknown: Map.delete(state.unknown, kind)})
  end

  defp message(other, state), do: message_info(other, state)

  defp message_info(other, state) do
    case Protocol.apply_message(other, state.board) do
      {:info, info} -> Driver.emit(state.owner, state.id, {:info, info})
      _ignored -> :ok
    end

    state
  end

  defp position(%{board: board} = state, board), do: state

  defp position(state, board) do
    Driver.emit(state.owner, state.id, {:position, board})
    %{state | board: board}
  end

  # --- bytes out ---------------------------------------------------------------

  # "Nice" update mode reports the clock only when its time changes. A clock
  # that is switched on and standing still therefore says nothing at all, and
  # the hall sees no clock where there plainly is one (2026-10-20). So it is
  # asked: at the handshake and at each resync, until it has answered - with
  # a time, or with "no clock here". A board that answers neither is asked
  # @clock_asks times and then left alone; a clock plugged in later still
  # speaks up the first time its time changes.
  @clock_asks 5

  defp ask_clock(%{clock?: true, clock_seen?: nil, clock_asks: asks} = state)
       when asks < @clock_asks,
       do: write(%{state | clock_asks: asks + 1}, :clock)

  defp ask_clock(state), do: state

  # What it wrote down while nobody was reading it: one long message, asked
  # for once per opening. Update mode is asked for again after it, in case
  # the question took the board out of it (DGT's text does not say; no
  # board on its own line was asked this yet).
  defp ask_history(%{history: :owed} = state) do
    update = if state.clock?, do: :update_nice, else: :update_board

    %{state | history: :asked, history_until: now() + @history_ms}
    |> write(:ee_moves)
    |> write(update)
  end

  defp ask_history(state), do: state

  # The same for the serial number and the firmware: asked in the handshake
  # straight after a reset, where a board can drop them, and then "Board" is
  # all the status page has to say (2026-10-20). Asked again until answered,
  # at most @clock_asks times each.
  defp ask_unknown(state) do
    Enum.reduce(state.unknown, state, fn
      {kind, asks}, state when asks < @clock_asks ->
        write(put_in(state.unknown[kind], asks + 1), kind)

      _done, state ->
        state
    end)
  end

  defp write(%{handle: nil} = state, _command), do: state

  defp write(state, command) do
    bytes = Protocol.command(command)

    if state.debug?,
      do: Logger.info("board #{state.port} tx #{Base.encode16(bytes, case: :lower)} (#{command})")

    Driver.emit(state.owner, state.id, {:raw, :tx, bytes})

    case state.transport.write(state.handle, bytes) do
      :ok -> state
      {:error, reason} -> lost(state, reason)
    end
  end

  defp write_bytes(state, bytes) do
    trace(state, :tx, bytes)
    state.transport.write(state.handle, bytes)
  end

  defp trace(state, direction, bytes) do
    if state.debug?,
      do: Logger.info("board #{state.port} #{direction} #{Base.encode16(bytes, case: :lower)}")

    Driver.emit(state.owner, state.id, {:raw, direction, bytes})
  end

  # More than one board answers: this port is a loop, and reading it as one
  # board gives nonsense. Nothing more is sent; the port is let go of, so
  # that it can be read as what it is, and looked at again later in case
  # the other boards were taken off.
  defp a_loop(state, addresses) do
    if state.debug?,
      do: Logger.info("board #{state.port}: a loop, #{inspect(addresses)} answer")

    state = let_go(state)
    if state.connected?, do: Driver.emit(state.owner, state.id, :disconnected)
    Driver.emit(state.owner, state.id, {:info, %{loop: addresses}})
    Process.send_after(self(), :open, state.loop_retry_ms)
    %{state | connected?: false, board: nil}
  end

  # The board is gone (no whole board for too long, or nothing but noise):
  # say so, close, and try again later.
  defp drop(state, reason) do
    if state.debug?, do: Logger.info("board #{state.port}: lost (#{inspect(reason)})")
    reopen(state, state.retry_ms)
  end

  # The line is gone - the port said so, a write failed, or the line's own
  # process died: the same, said once in the log and to the owner
  # (`{:line_lost, _}`), and tried again a little later each time it
  # happens again before the board is heard. Opened again, the board's
  # memory is read at the first resync as at any opening, so what was
  # played meanwhile still arrives.
  defp lost(%{handle: nil} = state, _reason), do: state

  defp lost(state, reason) do
    lost = Transport.lost(reason)
    failures = state.failures + 1
    retry = Transport.retry_after(state.retry_ms, failures)

    Logger.warning(
      "board #{state.port}: line lost - #{Transport.words(lost.why)} (#{lost.detail}) " <>
        "Opening it again in #{retry} ms."
    )

    Driver.emit(state.owner, state.id, {:line_lost, lost})
    reopen(%{state | failures: failures}, retry)
  end

  defp reopen(state, retry) do
    state = let_go(state)
    if state.connected?, do: Driver.emit(state.owner, state.id, :disconnected)
    Driver.emit(state.owner, state.id, {:poll, :missed})
    Process.send_after(self(), :open, retry)
    %{state | connected?: false, board: nil}
  end

  defp let_go(state) do
    if state.watch, do: Process.demonitor(state.watch, [:flush])
    state.transport.close(state.handle)
    %{state | handle: nil, watch: nil, buffer: <<>>}
  end

  defp heard_at(%{history_until: until, last_rx: rx} = state)
       when is_integer(until) and is_integer(rx) do
    if now() < until, do: max(state.last_dump, rx), else: state.last_dump
  end

  defp heard_at(state), do: state.last_dump

  defp now, do: System.monotonic_time(:millisecond)
end
