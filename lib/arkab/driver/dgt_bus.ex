defmodule Arkab.Driver.DgtBus do
  @moduledoc """
  A loop of DGT boards on one serial port: each board has an address, and
  each speaks only when asked.

  The bytes are `Arkab.Dgt.Bus`, corrected against a real loop of two boards
  on 2026-10-12 (`docs/real-loop-2026-10-12.md`). What that loop could not
  show - nobody moved a piece, no clock was attached - is said there and in
  `Arkab.Dgt.Bus.unverified/0`, and this driver is built so that it does
  not depend on it: see "Why a dump as well" below.

  ## How it is built

  One process per serial port (the bus), started on demand and found by the
  port's name. A board is `attach/4`ed to it with its address and its owner;
  the bus then sends that owner the same `{:driver, id, event}` messages any
  driver sends, so nothing above knows a board is on a loop. When the last
  board lets go, the bus tells the boards to leave bus mode, closes the port
  and stops.

  ## The questions

  One at a time: a question is written, its answer awaited, then the next
  (a real board drops questions that arrive back to back). A board gets, in
  turn with the others:

  - **"what changed?"** - the usual question. Six bytes back when nothing
    did, some 16 ms there and back; otherwise the squares that changed, each
    applied to the picture of that board, and the clock time when a lever
    went over (which is the moment the clock itself is asked);
  - **"your whole board"** every `dump_ms` (3 s, longer on a full loop) - 70
    bytes, 80 ms;
  - **"your clock"** every `clock_ms` (1 s, longer on a full loop) - 13
    bytes, 31 ms.

  A board met for the first time (or back after being away) is first asked
  what changed - the answer is its whole memory since it was switched on,
  up to a second and a half of it, and is thrown away - then its version,
  then its whole board, then its memory ("from start", sent on as
  `{:history, events}`). The memory is asked for again when "what changed?"
  says the board was switched off and on (0x6A), or carries the watchdog's
  0x7C after a question the board did not answer.

  The 0x7C on its own is not a restart. DGT's `dgtbrd13.h` says a watchdog
  that times out writes 0x7C "and after that, the above described power-up
  procedure takes place": three 0x7F, 0x6A and a scan of the pieces, which
  is the 0x6A this driver acts on anyway. A firmware 4.2 board in a hall
  (2026-11-29) wrote 0x7C, followed by 0x08, 287 times in a 3 kB memory,
  every few moves, with one 0x6A in the lot and no missed question; each
  one used to cost a re-read of the whole memory, 26 in 84 minutes, three
  seconds of the line apiece. And the memory of a board that was heard all
  along holds nothing new: in that recording each memory was exactly the
  one before it plus the answers to "what changed?" in between.

  ## Its memory, one board at a time

  A memory is a second and a half of line, and while it comes nobody else
  is asked anything. So only one board's memory is asked for at a time, and
  `history_gap_ms` (500) of ordinary questions to everybody go between two
  of them: twelve boards coming back at once are read back one after the
  other, while the moves on all twelve keep coming in. A memory that does
  not come back whole is asked for once more, then left unread.

  Not in pieces, and not interleaved: "from start" has no offset or length,
  so a memory is one answer, a millisecond a byte (some three seconds for
  3 kB), and the loop is one wire that only one board may talk on. A
  question written while it comes falls on top of it - and the one time
  that was done (2026-10-12, a single-board command into a newer board's
  memory) that question went unanswered and the board wrote 0x7C. The only way to a
  shorter memory is 0x85, a start-of-game mark written into the board,
  which this driver does not send (`Arkab.Dgt.Bus`). So the one remedy is
  to read it only when it can hold something new.

  ## Why a dump as well

  That "what changed?" reports a move as it is made is what DGT's text says
  and what the boards' memories look like; it was not SEEN, because nobody
  was at the boards. The whole-board question is what the single-board
  driver has been verified with, cannot be misread, and wins whenever the
  two disagree. If the changes should fail on some board, moves arrive up
  to `dump_ms` late instead of at once; they do not arrive wrong.

  ## A board that does not answer

  `reply_ms` (200) of silence is a **missed poll**, reported as such, and
  the next thing that board is asked is its whole board (a lost answer to
  "what changed?" took its changes with it). After `lost_after` (5) in a row
  the board is reported disconnected; it is then asked only every
  `absent_ms` (2 s), so that the others are not kept waiting for it, and is
  back the moment it answers.

  A board that answers after its time (the answer arrives while another
  board is being asked) is not a board that is not there: the answer is
  recognised by its address and its kind, logged with how late it was, and
  that board is given that long plus 100 ms from then on, up to a second.
  Without that, a board a little slower than the others would miss every
  poll and its answers would be thrown away as strays, one question late,
  for ever. The first miss of each run is logged too, so that a log says
  which board missed which question.

  ## A line that goes away

  The port reports an error, a write fails, or the line's own process
  dies (a USB adapter pulled or wedged, or the serial library giving up
  on it: `Arkab.Transport.Uart`). Then every board on the loop is
  `:disconnected`, hears `{:line_lost, %{why, detail}}`, and the port is
  opened again after `retry_ms` (3 s), then twice and four times that
  while it keeps failing, until a board answers. A warning in the log
  says which. Each board is then met anew, its memory read back included,
  so moves made while the line was down still arrive. Nothing about it
  is a crash; a bus that stops with its line already gone says no
  goodbye to it.

  ## A board nobody told us about

  Every `discover_ms` (10 s) each board that is answering is told to sit out
  the next ping, and a ping goes to everybody. Nobody is waited for: the
  questions go on. A board that was plugged into the loop since answers
  within a second with its address; it is pinged once more by name (two
  answers on top of each other can look like an address nobody has), and
  then handed to `:stranger` (`config :arkab, :loop_stranger`, a
  `fn port, address` or `{module, function}`: Alnasl gives it a row, the
  bridge starts reading it), once. Its answer may fall on top of another board's and
  spoil one poll - of which there are sixty a second.

  ## As a driver

  `start_link/1` (the `Arkab.Driver` callback) is what a board's process
  calls: it makes sure the bus for `:port` runs and attaches `:address` to
  it. The process it returns stands for that attachment.
  """

  use GenServer

  @behaviour Arkab.Driver

  require Logger

  alias Arkab.{Driver, Transport}
  alias Arkab.Dgt.{Bus, Loop, Protocol}

  @bus_opts [
    :transport,
    :debug,
    :reply_ms,
    :gap_ms,
    :lost_after,
    :absent_ms,
    :dump_ms,
    :clock_ms,
    :discover_ms,
    :history_gap_ms,
    :retry_ms,
    :silence_reopen_ms,
    :silence_retry_ms,
    :silence_max_retry_ms,
    :stranger
  ]

  # What a board is asked first, each time it is met: what changed since it
  # was switched on (thrown away), its version, its whole board, and its
  # memory (`:history`, sent on as `{:history, events}`).
  @met [:flush, :version, :board, :history]

  # A memory that did not come back whole is asked for this many times.
  @history_tries 2

  # The longest a board is ever given to begin an answer, once it has shown
  # that it needs more than the default (it answered late, so it is there).
  @slowest_reply_ms 1_000

  # How long a memory may take to come back before another board's is
  # asked for: the longest a real one took (1467 bytes, a second and a
  # half), and room for one five times that. The answer's own silence
  # (`reply_ms`) ends a memory that stopped coming long before this.
  @slowest_history_ms 8_000

  # --- a board on the bus ------------------------------------------------------

  @impl Arkab.Driver
  def start_link(opts) do
    port = Keyword.fetch!(opts, :port)
    address = Keyword.fetch!(opts, :address)
    owner = Keyword.fetch!(opts, :owner)
    id = Keyword.fetch!(opts, :id)

    Agent.start_link(fn ->
      {:ok, bus} = ensure(port, Keyword.take(opts, @bus_opts))
      # A bus that dies takes its boards' drivers with it, so that each
      # board's process starts a new one.
      Process.link(bus)
      attach(bus, address, owner, id)
      {bus, address}
    end)
  end

  @doc "The bus process for `port`, started if need be."
  def ensure(port, opts \\ []) do
    case whereis(port) do
      nil ->
        case DynamicSupervisor.start_child(
               Arkab.BusSupervisor,
               {__MODULE__, [{:port, port} | opts]}
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          error -> error
        end

      pid ->
        {:ok, pid}
    end
  end

  @doc "The bus process for `port`, or `nil`."
  def whereis(port) do
    case Registry.lookup(Arkab.BusRegistry, port) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  def child_spec(opts) do
    %{id: {__MODULE__, opts[:port]}, start: {__MODULE__, :start_bus, [opts]}, restart: :temporary}
  end

  def start_bus(opts) do
    GenServer.start_link(__MODULE__, opts,
      name: {:via, Registry, {Arkab.BusRegistry, Keyword.fetch!(opts, :port)}}
    )
  end

  @doc "Puts `address` in the rotation; its events go to `owner` as `{:driver, id, event}`."
  def attach(bus, address, owner, id), do: GenServer.call(bus, {:attach, address, owner, id})

  def detach(bus, address), do: GenServer.call(bus, {:detach, address})

  @doc "The rotation as it stands: `[%{address, answered, missed, connected?}]`."
  def stats(bus), do: GenServer.call(bus, :stats)

  @doc """
  How the line is doing: `%{polls, trip_ms, worst_trip_ms, cycle_ms,
  worst_cycle_ms}` - the median and the worst time from a question to its
  whole answer, and from one "what changed?" to a board to the next to the
  same board (how late a move can be), over the last few hundred of each.
  """
  def timing(bus), do: GenServer.call(bus, :timing)

  @doc "Every address heard on the loop since the port was opened, attached or not."
  def present(bus), do: GenServer.call(bus, :present)

  # --- the bus -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    port = Keyword.fetch!(opts, :port)
    Process.flag(:trap_exit, true)

    state = %{
      port: port,
      transport: Keyword.get(opts, :transport) || Transport.for_port(port),
      handle: nil,
      # The monitor on the line's process (`Transport.watch/1`).
      watch: nil,
      # Lines lost and opens failed since a board last answered: how long
      # the next open waits (`Transport.retry_after/2`).
      failures: 0,
      buffer: <<>>,
      # address => a board (see `new_board/2`)
      boards: %{},
      order: [],
      # Addresses that answered a ping and have no row: told about once.
      strangers: MapSet.new(),
      stranger:
        stranger(Keyword.get(opts, :stranger) || Application.get_env(:arkab, :loop_stranger)),
      # The question out now: %{address, kind, timer, ref, at, tx, rx}
      waiting: nil,
      # The last question that went unanswered: `{address, kind, asked_at}`.
      # An answer to it that comes after all is a late answer, not a stray.
      timed_out: nil,
      # Questions that go before the rotation: the discovery's.
      plan: [],
      # "Due now" is the time now, not 0: the monotonic clock may be negative.
      discover_at: now(),
      trips: [],
      cycles: [],
      polls: 0,
      debug?: Keyword.get(opts, :debug, false),
      reply_ms: Keyword.get(opts, :reply_ms) || Loop.reply_ms(),
      # No pause between an answer and the next question: 340 of them in a
      # row were all answered. (A stand-in line answers in no time at all,
      # and is given a moment so that it does not spin.)
      gap_ms:
        Keyword.get(opts, :gap_ms) ||
          Application.get_env(:arkab, :loop_gap_ms, if(fake?(port), do: 5, else: 0)),
      lost_after: Keyword.get(opts, :lost_after, 5),
      absent_ms: Keyword.get(opts, :absent_ms, 2_000),
      dump_ms: Keyword.get(opts, :dump_ms, 3_000),
      clock_ms: Keyword.get(opts, :clock_ms, 1_000),
      discover_ms:
        Keyword.get(opts, :discover_ms) || Application.get_env(:arkab, :loop_discover_ms, 10_000),
      retry_ms: Keyword.get(opts, :retry_ms, 3_000),
      silence_reopen_ms: Keyword.get(opts, :silence_reopen_ms, 15_000),
      silence_retry_ms: Keyword.get(opts, :silence_retry_ms, 2_000),
      silence_max_retry_ms: Keyword.get(opts, :silence_max_retry_ms, 30_000),
      last_rx_ms: nil,
      silence_timer: nil,
      reset_lines?: false,
      # One board's memory at a time, and this long between two of them:
      # the others are asked what changed in between (`question/3`).
      history_gap_ms: Keyword.get(opts, :history_gap_ms, 500),
      history_free_at: now()
    }

    send(self(), :open)
    {:ok, state}
  end

  defp new_board(owner, id) do
    %{
      owner: owner,
      id: id,
      ref: Process.monitor(owner),
      board: nil,
      clock: nil,
      connected?: false,
      misses: 0,
      # A question went unanswered since the last answer to "what changed?":
      # the board may have been away in between (`take/6`, `:restarted`).
      gap?: false,
      # How long this board gets to begin an answer, when it has shown that
      # the loop's default is too short for it.
      reply_ms: nil,
      answered: 0,
      missed: 0,
      # What a board is asked before the rotation's usual questions.
      todo: @met,
      history_tries: 0,
      dump_at: now(),
      clock_at: now(),
      retry_at: now(),
      asked_at: nil
    }
  end

  @impl GenServer
  def handle_call({:attach, address, owner, id}, _from, state) do
    state = remove(state, address)

    state = %{
      state
      | boards: Map.put(state.boards, address, new_board(owner, id)),
        order: state.order ++ [address],
        strangers: MapSet.delete(state.strangers, address)
    }

    {:reply, :ok, state}
  end

  def handle_call({:detach, address}, _from, state),
    do: state |> remove(address) |> stop_when_empty(:reply)

  def handle_call(:stats, _from, state) do
    stats =
      for address <- Enum.sort(Map.keys(state.boards)) do
        state.boards[address]
        |> Map.take([:answered, :missed, :connected?])
        |> Map.put(:address, address)
      end

    {:reply, stats, state}
  end

  def handle_call(:timing, _from, state) do
    {:reply,
     %{
       polls: state.polls,
       trip_ms: median(state.trips),
       worst_trip_ms: Enum.max(state.trips, fn -> nil end),
       cycle_ms: median(state.cycles),
       worst_cycle_ms: Enum.max(state.cycles, fn -> nil end)
     }, state}
  end

  def handle_call(:present, _from, state) do
    answering = for {address, %{connected?: true}} <- state.boards, do: address
    {:reply, Enum.sort(answering ++ MapSet.to_list(state.strangers)), state}
  end

  defp median([]), do: nil
  defp median(list), do: list |> Enum.sort() |> Enum.at(div(length(list), 2))

  @impl GenServer
  def handle_info(:open, %{handle: nil} = state) do
    open_opts =
      if state.reset_lines?,
        do: [baud: Protocol.baud(), reset_lines: true],
        else: [baud: Protocol.baud()]

    case state.transport.open(state.port, open_opts) do
      {:ok, handle} ->
        state.transport.write(handle, Bus.to_busmode())
        # A question in the same breath as that byte gets lost.
        Process.send_after(self(), :poll, Loop.settle_ms())
        t = now()

        {:noreply,
         %{
           state
           | handle: handle,
             watch: Transport.watch(handle),
             buffer: <<>>,
             waiting: nil,
             plan: [],
             last_rx_ms: t,
             silence_timer: schedule_silence_check(state.silence_reopen_ms),
             reset_lines?: false,
             discover_at: t + first_look(state)
         }}

      {:error, reason} ->
        if state.debug?,
          do: Logger.info("board bus #{state.port}: cannot open: #{inspect(reason)}")

        for {_address, board} <- state.boards,
            do: Driver.emit(board.owner, board.id, {:info, %{error: inspect(reason)}})

        state = %{state | failures: state.failures + 1}

        retry =
          if state.reset_lines?,
            do:
              silence_retry_after(
                state.silence_retry_ms,
                state.silence_max_retry_ms,
                state.failures
              ),
            else: Transport.retry_after(state.retry_ms, state.failures)

        Process.send_after(self(), :open, retry)
        {:noreply, state}
    end
  end

  def handle_info(:open, state), do: {:noreply, state}

  def handle_info(:silence_check, %{handle: nil} = state),
    do: {:noreply, %{state | silence_timer: nil}}

  def handle_info(:silence_check, %{silence_reopen_ms: ms} = state)
      when is_integer(ms) and ms > 0 do
    elapsed = now() - (state.last_rx_ms || now())

    if elapsed >= ms do
      Logger.warning(
        "board bus #{state.port}: no bus response for #{elapsed} ms; reopening UART and re-entering bus mode"
      )

      {:noreply, drop(%{state | silence_timer: nil, reset_lines?: true}, :silent_bus)}
    else
      timer = schedule_silence_check(max(ms - elapsed, 50))
      {:noreply, %{state | silence_timer: timer}}
    end
  end

  def handle_info(:silence_check, state), do: {:noreply, %{state | silence_timer: nil}}

  # The next question.
  def handle_info(:poll, %{waiting: nil, handle: handle} = state) when handle != nil do
    case next(state, now()) do
      {nil, state} ->
        Process.send_after(self(), :poll, 50)
        {:noreply, state}

      {:ping_everybody, state} ->
        # Nobody is waited for: whoever answers is heard between the
        # answers of the others.
        case write(state, Bus.command(:ping, 0)) do
          {:ok, state} ->
            again(state)
            {:noreply, state}

          {:error, state} ->
            {:noreply, state}
        end

      {{kind, address}, state} ->
        frame = Bus.command(command(kind), address)

        case write(state, frame) do
          {:ok, state} ->
            ref = make_ref()

            waiting = %{
              address: address,
              kind: kind,
              ref: ref,
              timer: Process.send_after(self(), {:no_answer, ref}, reply_ms(state, address)),
              at: now(),
              first_byte_at: nil,
              damaged: 0,
              tx: frame,
              rx: <<>>
            }

            {:noreply, %{state | waiting: waiting}}

          {:error, state} ->
            {:noreply, state}
        end
    end
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:no_answer, ref}, %{waiting: %{ref: ref} = waiting} = state) do
    state = %{
      state
      | waiting: nil,
        buffer: <<>>,
        timed_out: {waiting.address, waiting.kind, waiting.at}
    }

    if state.debug? or run_starts?(state, waiting.address) do
      Logger.warning(
        "board bus #{state.port}: #{waiting.address} did not answer #{waiting.kind} " <>
          "within #{reply_ms(state, waiting.address)} ms: #{heard(waiting)}#{line_hint(waiting)}"
      )
    end

    state =
      if is_map_key(state.boards, waiting.address),
        do:
          update_in(
            state.boards[waiting.address],
            &(&1 |> damage_into_capture(waiting) |> missed(state))
          ),
        else: state

    state = if waiting.kind == :history, do: history_missed(state, waiting.address), else: state

    again(state)
    {:noreply, state}
  end

  def handle_info({:no_answer, _stale}, state), do: {:noreply, state}

  # The line's own process died: the adapter was pulled or hung, or the
  # serial library gave up on it (`Arkab.Transport.Uart`). The boards are
  # not lost over it: the line is.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{watch: ref} = state),
    do: {:noreply, drop(%{state | watch: nil}, Transport.exit_reason(reason))}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.boards, fn {_address, board} -> board.ref == ref end) do
      {address, _board} -> state |> remove(address) |> stop_when_empty(:noreply)
      nil -> {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, state) do
    case state.transport.message(message) do
      {:data, bytes} -> {:noreply, received(state, bytes)}
      {:error, reason} -> {:noreply, drop(state, reason)}
      nil -> {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, %{handle: handle, transport: transport}) when handle != nil do
    # Left as a program that expects single boards would like them - if
    # the line is still there to say it on. A transport that went away
    # under us (2026-11-29: a UART already dead, and its `noproc` the
    # last crash of three) is nothing to say goodbye to.
    transport.write(handle, Bus.command(:end_busmode, 0))
    transport.close(handle)
  catch
    :exit, _gone -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # --- which question ----------------------------------------------------------

  defp next(%{plan: [step | plan]} = state, _now), do: {step, %{state | plan: plan}}

  defp next(%{boards: boards} = state, _now) when boards == %{}, do: {nil, state}

  defp next(state, now) do
    if now >= state.discover_at do
      answering = for address <- state.order, state.boards[address].connected?, do: address
      plan = Enum.map(answering, &{:ignore, &1}) ++ [:ping_everybody]
      next(%{state | plan: plan, discover_at: now + state.discover_ms}, now)
    else
      turn(state, state.order, now)
    end
  end

  # The first board in the rotation that is due; it goes to the back.
  defp turn(state, [], _now), do: {nil, state}

  defp turn(state, [address | rest], now) do
    board = state.boards[address]

    if board.connected? or now >= board.retry_at do
      kind = question(board, now, state)
      order = List.delete(state.order, address) ++ [address]
      state = %{state | order: order}

      # Nobody else's memory until this one is in, or given up on.
      state =
        if kind == :history,
          do: %{state | history_free_at: now + @slowest_history_ms},
          else: state

      state =
        if kind == :changes do
          cycles =
            if board.asked_at, do: keep([now - board.asked_at | state.cycles]), else: state.cycles

          put_in(%{state | cycles: cycles}.boards[address].asked_at, now)
        else
          state
        end

      {{kind, address}, state}
    else
      turn(state, rest, now)
    end
  end

  # A memory is asked for when no other board's is on its way or just was:
  # until then the board is asked what it is always asked.
  defp question(%{todo: [:history | rest]} = board, now, state) do
    if now >= state.history_free_at,
      do: :history,
      else: question(%{board | todo: rest}, now, state)
  end

  defp question(%{todo: [first | _]}, _now, _state), do: first

  defp question(board, now, _state) do
    cond do
      now >= board.dump_at -> :board
      now >= board.clock_at -> :clock
      true -> :changes
    end
  end

  defp command(:flush), do: :changes
  defp command(:history), do: :from_start
  defp command(:ignore), do: :ignore_next_ping
  defp command(:verify), do: :ping
  defp command(kind), do: kind

  defp keep(list), do: Enum.take(list, 400)

  # --- answers -----------------------------------------------------------------

  defp received(state, bytes) do
    if state.debug?,
      do: Logger.info("board bus #{state.port} rx #{Base.encode16(bytes, case: :lower)}")

    {answers, rest} = Bus.parse(state.buffer <> bytes)
    state = %{state | buffer: rest} |> still_talking(bytes)
    Enum.reduce(answers, state, &answer/2)
  end

  # A long answer is allowed its length: the silence is what is timed.
  defp still_talking(%{waiting: %{} = waiting} = state, bytes) do
    Process.cancel_timer(waiting.timer)
    timer = Process.send_after(self(), {:no_answer, waiting.ref}, state.reply_ms)
    first = waiting.first_byte_at || now()
    %{state | waiting: %{waiting | timer: timer, rx: waiting.rx <> bytes, first_byte_at: first}}
  end

  defp still_talking(state, _bytes), do: state

  defp answer({:bad_checksum, _address}, %{waiting: %{} = waiting} = state),
    do: %{state | waiting: %{waiting | damaged: waiting.damaged + 1}}

  defp answer({:bad_checksum, _address}, state), do: state

  defp answer({address, message}, %{waiting: %{address: address, kind: kind} = waiting} = state)
       when is_map_key(state.boards, address) do
    if fits?(kind, message) do
      Process.cancel_timer(waiting.timer)
      again(state)
      t = now()

      state = %{
        state
        | waiting: nil,
          polls: state.polls + 1,
          trips: keep([t - waiting.at | state.trips]),
          failures: 0,
          last_rx_ms: t
      }

      board =
        state.boards[address]
        |> answered()
        |> into_capture(waiting, message)
        |> take(kind, message, address, t, state)

      state =
        if kind == :history, do: %{state | history_free_at: t + state.history_gap_ms}, else: state

      put_in(state.boards[address], board)
    else
      stray(state, address, message)
    end
  end

  # The address that answered a ping to everybody answers to its name too:
  # it is a board, not two answers that fell on top of each other.
  defp answer(
         {address, {:ping, _}},
         %{waiting: %{address: address, kind: :verify} = waiting} = state
       ) do
    Process.cancel_timer(waiting.timer)
    again(state)
    if state.debug?, do: Logger.info("board bus #{state.port}: a new board answers as #{address}")
    state.stranger.(state.port, address)
    %{state | waiting: nil, strangers: MapSet.put(state.strangers, address), last_rx_ms: now()}
  end

  defp answer({address, message}, state),
    do: stray(%{state | last_rx_ms: now()}, address, message)

  # An answer nobody is waiting for. A ping from an address without a row
  # is a board that was plugged into the loop.
  defp stray(state, address, {:ping, _}) when not is_map_key(state.boards, address) do
    if MapSet.member?(state.strangers, address) or {:verify, address} in state.plan,
      do: state,
      else: %{state | plan: state.plan ++ [{:verify, address}]}
  end

  # The board did answer, but after the time it was given: how late says
  # whether the answer time is too short for it (a number just over it) or
  # the board was not there at all (no late answer, ever).
  defp stray(%{timed_out: {address, kind, asked_at}} = state, address, message)
       when is_map_key(state.boards, address) do
    if fits?(kind, message) do
      Logger.warning(
        "board bus #{state.port}: #{address} answered #{kind} #{now() - asked_at} ms after " <>
          "it was asked, #{now() - asked_at - state.reply_ms} ms too late"
      )

      # Given what it needs from now on, within reason.
      late = now() - asked_at
      state = %{state | timed_out: nil}
      put_in(state.boards[address].reply_ms, min(late + 100, @slowest_reply_ms))
    else
      state
    end
  end

  defp stray(state, _address, _message), do: state

  # What "did not answer" heard instead: silence, or bytes that were not an
  # answer to it. A log line that says only "did not answer" cannot tell a
  # board that is mute from a port that mangles what it says.
  @heard_bytes 96

  defp heard(%{rx: <<>>}), do: "nothing came back"

  defp heard(waiting) do
    shown = binary_part(waiting.rx, 0, min(byte_size(waiting.rx), @heard_bytes))
    more = if byte_size(waiting.rx) > @heard_bytes, do: "...", else: ""

    damaged =
      if waiting.damaged > 0, do: ", #{waiting.damaged} damaged (bad checksum)", else: ""

    "#{byte_size(waiting.rx)} bytes came back from #{waiting.first_byte_at - waiting.at} ms on" <>
      "#{damaged}: #{Base.encode16(shown, case: :lower)}#{more}"
  end

  # A long answer that stops dead on a zero byte is not a mute board, it is
  # a line without power: see `Arkab.Dgt.Bus.dropped_mid_answer?/2`.
  defp line_hint(waiting) do
    if Bus.dropped_mid_answer?(command(waiting.kind), waiting.rx),
      do:
        "; the line dropped mid-answer - on a Mac or a new adapter, " <>
          "check that RTS is on (and DTR off, for an old wooden board)",
      else: ""
  end

  defp reply_ms(state, address) do
    case state.boards[address] do
      %{reply_ms: ms} when is_integer(ms) -> max(ms, state.reply_ms)
      _none -> state.reply_ms
    end
  end

  # One line for the first miss of a run, not one for each of the 300 a
  # minute a board that is not there can make.
  defp run_starts?(state, address) do
    match?(%{misses: 0}, state.boards[address])
  end

  defp fits?(:flush, {:changes, _}), do: true
  defp fits?(:changes, {:changes, _}), do: true
  defp fits?(:board, {:board, _}), do: true
  defp fits?(:clock, {:clock, _}), do: true
  defp fits?(:clock, {:clock_ack, _}), do: true
  defp fits?(:version, {:version, _}), do: true
  defp fits?(:history, {:from_start, _}), do: true
  defp fits?(:ignore, {:ping, _}), do: true
  defp fits?(_kind, _message), do: false

  defp answered(board) do
    Driver.emit(board.owner, board.id, {:poll, :ok})
    unless board.connected?, do: Driver.emit(board.owner, board.id, :connected)
    %{board | misses: 0, answered: board.answered + 1, connected?: true}
  end

  # The bytes go into the capture when they said something: sixty "nothing
  # changed" a second would bury the rest.
  defp into_capture(board, %{kind: kind}, message)
       when kind == :ignore or (kind == :changes and message == {:changes, <<>>}),
       do: board

  defp into_capture(board, waiting, _message) do
    Driver.emit(board.owner, board.id, {:raw, :tx, waiting.tx})
    Driver.emit(board.owner, board.id, {:raw, :rx, waiting.rx})
    board
  end

  # Something came back and it was no answer: damaged, cut off, or two boards
  # at once. That is what a recording of a bad line is for, and it is never
  # sixty a second: a question waits out its time first. Silence has no bytes
  # to keep; the miss says it.
  defp damage_into_capture(board, %{rx: <<>>}), do: board
  defp damage_into_capture(board, waiting), do: into_capture(board, %{waiting | kind: nil}, nil)

  # The board's whole memory since it was switched on: not news.
  defp take(board, :flush, _message, _address, _t, _state),
    do: %{done(board, :flush) | gap?: false}

  # Its memory read back: sent on as it is, for whoever keeps the game.
  defp take(board, :history, {:from_start, data}, _address, _t, _state) do
    Driver.emit(board.owner, board.id, {:history, Bus.history(data)})
    %{done(board, :history) | history_tries: 0}
  end

  defp take(board, :ignore, _message, _address, _t, _state), do: board

  defp take(board, :version, {:version, version}, address, _t, _state) do
    info = %{firmware: version, loop_number: address}

    info =
      case Bus.serial(address, version) do
        nil -> info
        serial -> Map.put(info, :serial, serial)
      end

    Driver.emit(board.owner, board.id, {:info, info})
    done(board, :version)
  end

  defp take(board, :board, {:board, squares}, _address, t, state) do
    board
    |> position(squares)
    |> Map.put(:dump_at, t + every(state, :dump_ms, 500))
    |> done(:board)
  end

  defp take(board, :changes, {:changes, data}, _address, t, _state) do
    Enum.reduce(Bus.changes(data), board, fn
      {:field, square, piece}, %{board: squares} = board when squares != nil ->
        position(board, put_elem(squares, square, piece))

      # The lever went over: the clock has something to say now.
      {:clock, _side, _ms}, board ->
        %{board | clock_at: t}

      # It was switched off and on (or its watchdog went off, which DGT says
      # is followed by the same power-up): its picture is not ours any more,
      # and what it wrote down meanwhile is read back.
      :power_up, board ->
        %{board | dump_at: t, todo: wants_history(board.todo), history_tries: 0}

      # The watchdog's byte on its own. A board that answered every question
      # since its last answer has nothing in its memory that "what changed?"
      # did not already bring: re-reading it is three seconds of a line for
      # nothing, and firmware 4 writes this byte every few moves. Only after
      # a silence is it worth the read.
      :restarted, %{gap?: true} = board ->
        %{board | dump_at: t, todo: wants_history(board.todo), history_tries: 0}

      :restarted, board ->
        %{board | dump_at: t}

      _other, board ->
        board
    end)
    |> Map.put(:gap?, false)
  end

  defp take(board, :clock, {:clock, clock}, _address, t, state) do
    board = %{board | clock_at: t + every(state, :clock_ms, 250)}

    case Protocol.reading(clock) do
      nil ->
        # A board that never had a clock says nothing about clocks.
        if is_map(board.clock),
          do: Driver.emit(board.owner, board.id, {:info, %{clock: false}})

        %{board | clock: if(board.clock, do: :off)}

      reading ->
        if reading != board.clock do
          Driver.emit(board.owner, board.id, {:clock, reading})

          if clock.battery_low?,
            do: Driver.emit(board.owner, board.id, {:info, %{clock_battery_low: true}})
        end

        %{board | clock: reading}
    end
  end

  defp take(board, :clock, {:clock_ack, _}, _address, t, state),
    do: %{board | clock_at: t + every(state, :clock_ms, 250)}

  defp done(%{todo: [kind | rest]} = board, kind), do: %{board | todo: rest}
  defp done(board, _kind), do: board

  defp wants_history(todo), do: if(:history in todo, do: todo, else: todo ++ [:history])

  # A memory that did not come back, or not whole (a bad checksum is a miss
  # too): the slot is free again, and the board is asked once more - then
  # left alone. Its moves still come in as they are made; only what it did
  # while nobody listened stays unread.
  defp history_missed(state, address) do
    state = %{state | history_free_at: now() + state.history_gap_ms}

    case state.boards[address] do
      %{history_tries: tries} = board when tries + 1 >= @history_tries ->
        Logger.warning(
          "board bus #{state.port}: #{address} did not send its memory in #{tries + 1} tries; left unread"
        )

        put_in(state.boards[address], %{board | history_tries: 0, todo: board.todo -- [:history]})

      %{} = board ->
        put_in(state.boards[address], %{board | history_tries: board.history_tries + 1})

      nil ->
        state
    end
  end

  defp position(%{board: squares} = board, squares), do: board

  defp position(board, squares) do
    Driver.emit(board.owner, board.id, {:position, squares})
    %{board | board: squares}
  end

  # The whole-board and clock questions take 80 and 31 ms of a line that
  # carries 960 bytes a second: on a full loop they are asked less often, so
  # that most of the line stays with "what changed?".
  defp every(state, key, per_board) do
    answering = Enum.count(state.boards, fn {_address, board} -> board.connected? end)
    max(Map.fetch!(state, key), answering * per_board)
  end

  defp missed(board, state) do
    Driver.emit(board.owner, board.id, {:poll, :missed})
    misses = board.misses + 1
    t = now()

    board = %{
      board
      | misses: misses,
        missed: board.missed + 1,
        gap?: true,
        dump_at: t,
        # The first question after a single-board command is swallowed by
        # an old board: asked again at once. After that, at leisure.
        retry_at: if(board.connected? or misses < 2, do: t, else: t + state.absent_ms)
    }

    cond do
      misses == state.lost_after and board.connected? ->
        Driver.emit(board.owner, board.id, :disconnected)
        %{board | connected?: false, board: nil, todo: @met, history_tries: 0}

      true ->
        board
    end
  end

  defp write(state, frame) do
    if state.debug?,
      do: Logger.info("board bus #{state.port} tx #{Base.encode16(frame, case: :lower)}")

    case state.transport.write(state.handle, frame) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, drop(state, reason)}
    end
  end

  defp remove(state, address) do
    case state.boards[address] do
      nil ->
        state

      board ->
        Process.demonitor(board.ref, [:flush])

        %{
          state
          | boards: Map.delete(state.boards, address),
            order: List.delete(state.order, address)
        }
    end
  end

  # Nobody left to read: the port is let go of.
  defp stop_when_empty(%{boards: boards} = state, :reply) when boards == %{},
    do: {:stop, :normal, :ok, state}

  defp stop_when_empty(%{boards: boards} = state, :noreply) when boards == %{},
    do: {:stop, :normal, state}

  defp stop_when_empty(state, :reply), do: {:reply, :ok, state}
  defp stop_when_empty(state, :noreply), do: {:noreply, state}

  # The port itself is gone: every board on it is, until it opens again.
  # Each board is met anew then - its memory read back included, so what
  # was played while the line was down still arrives (`{:history, _}`).
  defp drop(%{handle: nil} = state, _reason), do: state

  defp drop(state, reason) do
    if state.watch, do: Process.demonitor(state.watch, [:flush])
    if state.silence_timer, do: Process.cancel_timer(state.silence_timer)
    state.transport.close(state.handle)

    lost = Transport.lost(reason)
    failures = state.failures + 1

    retry =
      if reason == :silent_bus,
        do: silence_retry_after(state.silence_retry_ms, state.silence_max_retry_ms, failures),
        else: Transport.retry_after(state.retry_ms, failures)

    Logger.warning(
      "board bus #{state.port}: line lost - #{Transport.words(lost.why)} (#{lost.detail}) " <>
        "Opening it again in #{retry} ms."
    )

    boards =
      Map.new(state.boards, fn {address, board} ->
        if board.connected?, do: Driver.emit(board.owner, board.id, :disconnected)
        Driver.emit(board.owner, board.id, {:line_lost, lost})

        {address,
         %{board | connected?: false, board: nil, misses: 0, todo: @met, history_tries: 0}}
      end)

    if state.waiting, do: Process.cancel_timer(state.waiting.timer)
    Process.send_after(self(), :open, retry)

    %{
      state
      | handle: nil,
        watch: nil,
        silence_timer: nil,
        failures: failures,
        boards: boards,
        waiting: nil,
        timed_out: nil,
        buffer: <<>>,
        plan: [],
        # A memory that was on its way when the line went is not coming.
        history_free_at: now()
    }
  end

  @doc """
  Exponential backoff with ±25% jitter (`base..max_ms`) used when reopening a
  bus after silence.
  """
  def silence_retry_after(base, max_ms, failures) do
    exp = min(base * Integer.pow(2, max(failures - 1, 0)), max_ms)
    factor = 0.75 + :rand.uniform() * 0.5
    exp |> Kernel.*(factor) |> round() |> max(1) |> min(max_ms)
  end

  defp schedule_silence_check(ms) when is_integer(ms) and ms > 0,
    do: Process.send_after(self(), :silence_check, ms)

  defp schedule_silence_check(_ms), do: nil

  # On to the next question. Without a timer when there is no pause: a
  # timer of 1 ms is 16 ms on Windows, which is a whole answer.
  defp again(%{gap_ms: 0}), do: send(self(), :poll)
  defp again(state), do: Process.send_after(self(), :poll, state.gap_ms)

  defp fake?(port), do: Transport.for_port(port) == Arkab.Transport.Fake

  # Whoever is told about a board nobody asked for. Nobody, by default: a
  # library does not decide what a new board means.
  defp stranger(fun) when is_function(fun, 2), do: fun
  defp stranger({module, function}), do: &apply(module, function, [&1, &2])
  defp stranger(nil), do: fn _port, _address -> :ok end

  # The first look for boards nobody told us about waits until the boards we
  # were told about have answered and can be told to sit it out: their
  # answers to a ping would fall on top of their first answers to us.
  defp first_look(state), do: min(2_000, state.discover_ms)

  defp now, do: System.monotonic_time(:millisecond)
end
