defmodule Arkab.Transport.UartFailuresTest do
  @moduledoc """
  The three crashes of a hall's Pi, 2026-11-29 16:15-16:22 UTC, with the
  serial library played by `Arkab.FakeUart` and everything above it real:

  1. `:port_timed_out` - the library's process gave up on a write;
  2. a `FunctionClauseError` in the library's `handle_info/2` - its helper
     program's port said something it has no clause for;
  3. `noproc` in `Arkab.Driver.DgtBus.terminate/2` - a goodbye written to
     a UART that was already dead.

  Each must be a board that lost its line and gets it back, said once as
  `{:line_lost, _}`, with no crash anywhere: not in the driver, not in the
  library's process (whose last words become a warning), not in whoever
  opened the port. A genuine mistake must still be a crash.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arkab.{Board, CrashCatcher, FakeUart}
  alias Arkab.Dgt.Emulator
  alias Arkab.Driver.{DgtBus, DgtSerial}
  alias Arkab.FakeUart.Line
  alias Arkab.Transport
  alias Arkab.Transport.{Uart, UartReports}

  @addresses [6310, 12_799]

  defmodule Exiting do
    @moduledoc "A transport whose every call exits, as a call to a dead process does."
    def write(pid, _data), do: GenServer.call(pid, :anything)
    def close(pid), do: GenServer.stop(pid)
  end

  setup do
    before = Application.get_env(:arkab, :uart_library)
    Application.put_env(:arkab, :uart_library, FakeUart)

    on_exit(fn ->
      if before,
        do: Application.put_env(:arkab, :uart_library, before),
        else: Application.delete_env(:arkab, :uart_library)
    end)

    CrashCatcher.attach()
    start_supervised!(Arkab.Drivers)
    :ok
  end

  defp start_loop(name) do
    port = "/dev/ttyFAKE-#{name}"
    start_supervised!({Line, port: port, device: {Emulator, Emulator.loop(@addresses)}})

    {:ok, bus} =
      DgtBus.ensure(port,
        transport: Uart,
        discover_ms: 60_000,
        reply_ms: 200,
        retry_ms: 100
      )

    for address <- @addresses, do: DgtBus.attach(bus, address, self(), {port, address})
    for address <- @addresses, do: assert_receive({:driver, {^port, ^address}, :connected}, 3_000)
    {port, bus}
  end

  defp start_board(name) do
    port = "/dev/ttyFAKE-#{name}"
    start_supervised!({Line, port: port, device: {Emulator, Emulator.new()}})

    driver =
      start_supervised!(
        {DgtSerial, owner: self(), id: port, port: port, transport: Uart, retry_ms: 100},
        id: port
      )

    assert_receive {:driver, ^port, :connected}, 3_000
    {port, driver}
  end

  defp refute_crash_logged do
    refute_received {:logged_error, _event}
  end

  defp flush_driver_events do
    receive do
      {:driver, _id, _event} -> flush_driver_events()
    after
      0 -> :ok
    end
  end

  describe "1. the library gives up on a write (:port_timed_out)" do
    test "a loop loses its line, says so, and is read again; nothing crashed" do
      log =
        capture_log(fn ->
          {port, bus} = start_loop("HANG")
          uart = FakeUart.uart(port)
          ref = Process.monitor(uart)
          FakeUart.hang(port, 50)

          assert_receive {:DOWN, ^ref, :process, ^uart, reason}, 2_000
          assert Transport.exit_reason(reason) == :port_timed_out

          for address <- @addresses do
            assert_receive {:driver, {^port, ^address}, :disconnected}, 2_000

            assert_receive {:driver, {^port, ^address},
                            {:line_lost, %{why: :not_answering, detail: detail}}},
                           2_000

            assert detail =~ "port_timed_out"
          end

          for address <- @addresses,
              do: assert_receive({:driver, {^port, ^address}, :connected}, 3_000)

          assert Process.alive?(bus)
          assert DgtBus.whereis(port) == bus
          assert FakeUart.uart(port) not in [nil, uart]
        end)

      refute_crash_logged()
      assert log =~ "line lost - The serial adapter stopped answering."
      # The library's own last words: a warning that names the port.
      assert log =~ "serial port /dev/ttyFAKE-HANG: the serial library's process stopped"
    end

    test "a single board does the same" do
      capture_log(fn ->
        {port, driver} = start_board("HANG1")
        FakeUart.hang(port, 50)

        assert_receive {:driver, ^port, {:line_lost, %{why: :not_answering}}}, 5_000
        assert_receive {:driver, ^port, :connected}, 5_000
        assert Process.alive?(driver)
      end)

      refute_crash_logged()
    end
  end

  describe "2. the helper program's port says what the library has no clause for" do
    test "a single board loses its line, the message is said, and it is read again" do
      log =
        capture_log(fn ->
          {port, driver} = start_board("EXIT")
          uart = FakeUart.helper_exit(port)
          ref = Process.monitor(uart)

          assert_receive {:DOWN, ^ref, :process, ^uart, {:function_clause, _stack}}, 2_000
          assert_receive {:driver, ^port, :disconnected}, 2_000

          assert_receive {:driver, ^port, {:line_lost, %{why: :stopped, detail: detail}}}, 2_000
          assert detail =~ "exit_status"

          assert_receive {:driver, ^port, :connected}, 3_000
          assert Process.alive?(driver)
        end)

      refute_crash_logged()
      assert log =~ "no clause for"
      assert log =~ "{:exit_status, 1}"
    end

    test "a loop does the same" do
      capture_log(fn ->
        {port, bus} = start_loop("EXIT2")
        FakeUart.helper_exit(port)

        for address <- @addresses do
          assert_receive {:driver, {^port, ^address}, {:line_lost, %{why: :stopped}}}, 2_000
          assert_receive {:driver, {^port, ^address}, :connected}, 3_000
        end

        assert Process.alive?(bus)
      end)

      refute_crash_logged()
    end

    test "anything else the library cannot take is still a crash" do
      capture_log(fn ->
        {port, driver} = start_board("BOGUS")
        uart = FakeUart.uart(port)
        send(uart, :somebody_elses_mistake)

        assert_receive {:logged_error, %{level: :error, meta: %{crash_reason: _crash}}}, 2_000

        # And the board gets its line back all the same.
        assert_receive {:driver, ^port, {:line_lost, %{why: :stopped}}}, 2_000
        assert_receive {:driver, ^port, :connected}, 3_000
        assert Process.alive?(driver)
      end)
    end
  end

  describe "3. a UART that is already dead when the driver lets go" do
    test "a loop stopped with its line dead under it stops quietly" do
      capture_log(fn ->
        {port, bus} = start_loop("NOPROC")
        ref = Process.monitor(bus)

        # The bus has not heard yet (it is held), and is stopped: its
        # goodbye goes to a UART that is not there.
        :ok = :sys.suspend(bus)
        uart = FakeUart.kill(port)
        refute Process.alive?(uart)
        :ok = DynamicSupervisor.terminate_child(Arkab.BusSupervisor, bus)

        assert_receive {:DOWN, ^ref, :process, ^bus, :shutdown}, 2_000
      end)

      refute_crash_logged()
    end

    test "terminate survives a transport whose calls exit" do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _reason}

      assert :ok = DgtBus.terminate(:shutdown, %{handle: dead, transport: Exiting})
      assert :ok = DgtSerial.terminate(:shutdown, %{handle: dead, transport: Exiting})
      assert :ok = DgtBus.terminate(:shutdown, %{handle: dead, transport: Uart})
    end

    test "a loop whose UART simply vanishes is read again" do
      capture_log(fn ->
        {port, bus} = start_loop("KILLED")
        FakeUart.kill(port)

        for address <- @addresses do
          assert_receive {:driver, {^port, ^address}, {:line_lost, %{why: :stopped}}}, 2_000
          assert_receive {:driver, {^port, ^address}, :connected}, 3_000
        end

        assert Process.alive?(bus)
      end)

      refute_crash_logged()
    end
  end

  describe "a hung line" do
    test "does not hold up a loop on another port" do
      capture_log(fn ->
        {hung, _bus} = start_loop("SLOW")
        {other, other_bus} = start_loop("FINE")
        flush_driver_events()

        FakeUart.hang(hung, 800)
        Process.sleep(100)

        # The hung loop's bus is inside a write that will not come back
        # for most of a second; the other one answers, and its boards are
        # asked and answer, all along.
        {micros, _stats} = :timer.tc(fn -> DgtBus.stats(other_bus) end)
        assert micros < 200_000

        for address <- @addresses,
            do: assert_receive({:driver, {^other, ^address}, {:poll, :ok}}, 300)

        assert_receive {:driver, {^hung, _address}, {:line_lost, %{why: :not_answering}}}, 2_000
      end)

      refute_crash_logged()
    end

    test "is opened again later each time it fails again" do
      assert Transport.retry_after(100, 0) == 100
      assert Transport.retry_after(100, 1) == 100
      assert Transport.retry_after(100, 2) == 200
      assert Transport.retry_after(100, 3) == 400
      assert Transport.retry_after(100, 9) == 400
    end
  end

  describe "the moves made while the line was down" do
    test "come back from the board's memory once it is open again" do
      capture_log(fn ->
        {port, _bus} = start_loop("MEMORY")
        [first | _] = @addresses
        id = {port, first}

        # The first memory, read when the board was met.
        assert_receive {:driver, ^id, {:history, _events}}, 3_000

        Line.unplug(port)
        assert_receive {:driver, ^id, {:line_lost, %{why: :gone}}}, 2_000

        # e2-e4, played while nobody could hear it.
        start = Board.start()
        pawn = elem(start, 52)
        moved = start |> put_elem(52, elem(Board.empty(), 52)) |> put_elem(36, pawn)
        Line.update(port, &Emulator.set_board(&1, first, moved))

        Line.replug(port)
        assert_receive {:driver, ^id, :connected}, 3_000
        assert_receive {:driver, ^id, {:history, events}}, 3_000
        assert {:field, 36, pawn} in events
        assert {:field, 52, elem(Board.empty(), 52)} in events
      end)

      refute_crash_logged()
    end
  end

  describe "the UART and whoever opened it" do
    test "its death does not take the opener with it, and nothing it is asked exits" do
      port = "/dev/ttyFAKE-OPENER"
      start_supervised!({Line, port: port, device: {Emulator, Emulator.new()}})
      test = self()

      opener =
        spawn(fn ->
          {:ok, uart} = Uart.open(port, baud: 9600)
          send(test, {:opened, uart})

          receive do
            :write ->
              send(test, {:wrote, Uart.write(uart, <<0x40>>), Uart.close(uart)})
              receive do: (:never -> :ok)
          end
        end)

      assert_receive {:opened, uart}
      refute uart in elem(Process.info(opener, :links), 1)

      ref = Process.monitor(uart)
      capture_log(fn -> Process.exit(uart, :kill) end)
      assert_receive {:DOWN, ^ref, :process, ^uart, :killed}

      send(opener, :write)
      assert_receive {:wrote, {:error, :closed}, :ok}
      assert Process.alive?(opener)
      Process.exit(opener, :kill)
    end

    test "the opener's death takes the UART with it" do
      port = "/dev/ttyFAKE-KEEPER"
      start_supervised!({Line, port: port, device: {Emulator, Emulator.new()}})
      test = self()

      opener =
        spawn(fn ->
          {:ok, uart} = Uart.open(port, baud: 9600)
          send(test, {:opened, uart})
          receive do: (:never -> :ok)
        end)

      assert_receive {:opened, uart}
      ref = Process.monitor(uart)
      Process.exit(opener, :kill)
      assert_receive {:DOWN, ^ref, :process, ^uart, _reason}, 2_000
    end

    test "a hung write is an answer, not an exit" do
      port = "/dev/ttyFAKE-WRITE"
      start_supervised!({Line, port: port, device: {Emulator, Emulator.new()}})

      capture_log(fn ->
        {:ok, uart} = Uart.open(port, baud: 9600)
        FakeUart.hang(port, 20)
        assert {:error, :port_timed_out} = Uart.write(uart, <<0x40>>)
        assert :ok = Uart.close(uart)
      end)

      refute_crash_logged()
    end
  end

  describe "the library's last words" do
    # As Elixir's translator leaves them, in case it got there first.
    test "are a warning in the translated shape as well" do
      port = hd(Port.list())
      message = {port, {:exit_status, 1}}
      stack = [{FakeUart, :handle_info, [message, %{}], []}]

      in_uart = fn event ->
        task =
          Task.async(fn ->
            Process.put(:"$initial_call", {FakeUart, :init, 1})
            UartReports.filter(event, nil)
          end)

        Task.await(task)
      end

      translated = %{
        level: :error,
        msg: {:string, "GenServer terminating"},
        meta: %{
          crash_reason:
            {%FunctionClauseError{module: FakeUart, function: :handle_info, arity: 2}, stack}
        }
      }

      assert %{level: :warning, meta: meta, msg: {:string, said}} = in_uart.(translated)
      refute Map.has_key?(meta, :crash_reason)
      assert said =~ "exit_status"

      timed_out = %{translated | meta: %{crash_reason: {:port_timed_out, stack}}}
      assert %{level: :warning} = in_uart.(timed_out)

      # Not from a port: somebody's mistake.
      bogus = %{
        translated
        | meta: %{
            crash_reason:
              {%FunctionClauseError{module: FakeUart, function: :handle_info, arity: 2},
               [{FakeUart, :handle_info, [:bogus, %{}], []}]}
          }
      }

      assert in_uart.(bogus) == :ignore

      # Not the library's process: none of its business.
      assert UartReports.filter(timed_out, nil) == :ignore
    end
  end
end
