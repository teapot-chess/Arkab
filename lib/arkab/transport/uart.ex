defmodule Arkab.Transport.Uart do
  @moduledoc """
  A real serial port, through `circuits_uart`.

  The library is C code and is not always there: it is left out of the build
  on Windows unless asked for (see `mix.exs` and the README). So it is never
  named at compile time - the module is looked up when a port is opened, and
  `available?/0` says whether there is anything to open one with.

  Port names: `COM3` on Windows, `/dev/ttyUSB0` or `/dev/ttyACM0` on Linux,
  `/dev/cu.usbserial-...` or `/dev/cu.usbmodem...` on a Mac (a DGT USB
  board is a serial port to the system; the RS232 models hang on a USB
  adapter).

  A Mac lists every serial device twice, as `/dev/tty.X` and `/dev/cu.X`.
  The `tty.` one is for dial-in: opening it waits for a modem's carrier
  signal, which a chess board never sends. Only the `cu.` one is offered
  (`one_per_device/1`), so nobody has to know that.

  After every open RTS is switched on and DTR off, which is what DGT's own
  LiveChess ends up with (a USB capture of it, 2026-11-21: it opens with
  both on and drops DTR a second later). A DGT RS-232 board borrows the
  voltage for its transmitter from the host's lines, so with neither
  asserted - a Unix asks for neither, a Mac leaves whatever its adapter's
  driver likes - long answers fade out after a few bytes with a zero last.
  With DTR on as well, an old wooden board (firmware 1.9) on a loop does
  exactly the same: 0 of 15 whole boards complete with DTR on, 15 of 15 with
  it off, and the five 4.2 boards on that loop answered in full either way.
  So: RTS on, DTR off, on every system and for both drivers (`power_line/3`).

  ## When the library gives up

  A `Circuits.UART` is a process that talks to a helper program, and it
  has two ways of dying that have nothing to do with whoever calls it
  (both seen on a hall's Pi, 2026-11-29):

  - the helper does not answer a call within the call's time plus 400 ms -
    a USB adapter stuck in the kernel will do that - and the process exits
    with `:port_timed_out`;
  - the helper's port sends the process a message it has no clause for,
    and it dies of a `FunctionClauseError` in `handle_info/2`. The port is
    opened with `:exit_status` and nothing handles `{port, {:exit_status,
    n}}`, which is what a helper that exits sends; that it was that
    message is a reading of the library, not an observation.

  Neither is fixed in 1.7.0, the newest there is. So, here:

  - the UART is not linked to whoever opened the port. Its death is a line
    that went away (`Arkab.Transport.watch/1` tells a driver), never the
    death of the driver, the probe or the page that opened it. A keeper
    process links them the other way only: the opener gone, the UART goes
    too, helper and all (the four hundred and sixty-two helpers below are
    not coming back);
  - `write/2` and `close/1` on a UART that is dead or stuck return instead
    of taking the caller with them, and a write is given two seconds: a
    DGT command is a handful of bytes, and an adapter that has not taken
    five of them in two seconds is not going to;
  - the library's report of those two deaths is a warning, not a crash
    (`Arkab.Transport.UartReports`): an unplugged or wedged adapter is a
    fact of hall life, not a bug. Any other death of it is reported as the
    crash it is.
  """

  @behaviour Arkab.Transport

  require Logger

  # The longest a write is given before the line counts as stuck. The
  # library's own process gives up 400 ms after this, its caller 500.
  @write_ms 2_000

  # How long a UART is given to stop before it is killed.
  @stop_ms 1_000

  @doc """
  The serial library: `Circuits.UART`, unless `config :arkab, :uart_library`
  names a stand-in with the same functions (the tests do).
  """
  def library,
    do: Application.get_env(:arkab, :uart_library) || Module.concat(["Circuits", "UART"])

  @impl true
  def available?, do: Code.ensure_loaded?(library())

  @impl true
  def enumerate do
    if available?() do
      library()
      |> apply(:enumerate, [])
      |> Enum.map(fn {port, info} ->
        %{port: port, description: info[:description] || info[:manufacturer] || ""}
      end)
      |> one_per_device()
      |> Enum.sort_by(& &1.port)
    else
      []
    end
  rescue
    # Still an empty list - a port list that crashes the page helps nobody -
    # but a logged one: "no boards" with the reason swallowed cost a hall on
    # an old Mac an evening of reinstalling drivers that were fine.
    error ->
      Logger.warning(
        "serial ports could not be listed: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      []
  catch
    kind, reason ->
      Logger.warning(
        "serial ports could not be listed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      []
  end

  @doc """
  Drops a Mac's `/dev/tty.X` when `/dev/cu.X` is in the list too (see the
  moduledoc). Every other name passes untouched, so this is a no-op off a
  Mac.
  """
  def one_per_device(ports) do
    names = MapSet.new(ports, & &1.port)

    Enum.reject(ports, fn %{port: port} ->
      case port do
        "/dev/tty." <> device -> MapSet.member?(names, "/dev/cu." <> device)
        _other -> false
      end
    end)
  end

  @impl true
  def open(port, opts) do
    if available?() do
      settings = [
        speed: Keyword.get(opts, :baud, 9600),
        data_bits: 8,
        parity: :none,
        stop_bits: 1,
        flow_control: :none,
        active: true
      ]

      Arkab.Transport.UartReports.install()

      # Every UART process runs a helper program of its own, and a driver
      # retries a port that will not open from the same process, over and
      # over. A failed open used to keep its UART: one stray helper per try,
      # four hundred and sixty-two of them by the next afternoon, and then a
      # Mac with no processes left for anybody. A port that does not open
      # takes its UART down with it - also when the open itself is what
      # hung.
      with {:ok, pid} <- start() do
        case call(fn -> apply(library(), :open, [pid, port, settings]) end) do
          :ok ->
            power_line(library(), pid, port)

            # Its helper may have gone while its lines were set: that is a
            # port that did not open.
            if Process.alive?(pid), do: {:ok, pid}, else: {:error, :closed}

          failed ->
            close(pid)
            {:error, with({:error, reason} <- failed, do: reason)}
        end
      end
    else
      {:error, :no_serial_library}
    end
  end

  # A UART of its own, not linked to the caller (see the moduledoc), and
  # its keeper.
  defp start do
    case apply(library(), :start_link, []) do
      {:ok, pid} ->
        Process.unlink(pid)
        keep(self(), pid)
        {:ok, pid}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  defp keep(owner, pid) do
    spawn(fn ->
      owner_ref = Process.monitor(owner)
      uart_ref = Process.monitor(pid)

      receive do
        {:DOWN, ^owner_ref, :process, _owner, _reason} -> stop(pid)
        {:DOWN, ^uart_ref, :process, _pid, _reason} -> :ok
      end
    end)
  end

  @doc """
  Sets RTS on and DTR off on an open port, through `module` (`Circuits.UART` in
  life, a stand-in in the test). A refusal is logged and swallowed: a port
  that opened is better than a port that did not, even a stingy one. So is
  a UART that died or hung meanwhile - `open/2` looks at that next.
  """
  def power_line(module, pid, port) do
    for {name, line, on?} <- [{:dtr, :set_dtr, false}, {:rts, :set_rts, true}] do
      case call(fn -> apply(module, line, [pid, on?]) end) do
        :ok ->
          :ok

        other ->
          Logger.warning(
            "serial port #{port}: could not turn #{name} #{if on?, do: "on", else: "off"}: " <>
              inspect(other)
          )
      end
    end

    :ok
  end

  @doc """
  Writes `data`: `:ok`, or `{:error, reason}` - also when the UART is dead
  (`:closed`) or stuck (`:timeout`, `:port_timed_out`), which a driver
  takes for a line that went away (`Arkab.Transport.lost/1`). Only the
  exit of the call is turned into an answer: data that is not iodata
  still raises, in the caller, as the mistake it is.
  """
  @impl true
  def write(pid, data) do
    binary = IO.iodata_to_binary(data)
    call(fn -> apply(library(), :write, [pid, binary, @write_ms]) end)
  end

  # A call to the UART process, its exit turned into `{:error, reason}`.
  defp call(fun) do
    fun.()
  catch
    :exit, reason -> {:error, Arkab.Transport.exit_reason(reason)}
  end

  @doc """
  Lets go of the port: closed politely while the UART still answers (what
  was written last goes out before the helper lets go), then stopped - and
  killed if it will not stop. Never takes the caller with it, whatever
  state the UART is in.
  """
  @impl true
  def close(pid) do
    if Process.alive?(pid), do: call(fn -> apply(library(), :close, [pid]) end)
    stop(pid)
  end

  defp stop(pid) do
    GenServer.stop(pid, :normal, @stop_ms)
  catch
    :exit, _reason ->
      Process.exit(pid, :kill)
      :ok
  end

  @impl true
  def message({:circuits_uart, _port, {:error, reason}}), do: {:error, reason}
  def message({:circuits_uart, _port, data}) when is_binary(data), do: {:data, data}
  def message(_other), do: nil
end
