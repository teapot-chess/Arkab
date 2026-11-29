defmodule Arkab.BoardWatchdogTest do
  @moduledoc """
  The 0x7C a board writes into its memory, and when it is worth reading the
  memory again for it.

  The frames below are answers to "what changed?" from a firmware 4.2 board
  in a hall (2026-11-29, address 14678), byte for byte. Every one of them
  carries 0x7C, and every one of them used to make the driver read the
  whole memory again: 26 times in 84 minutes, three seconds of the line
  each, with the board answering every question throughout.
  """

  use ExUnit.Case, async: false

  alias Arkab.Dgt.{Bus, Emulator}
  alias Arkab.Driver.DgtBus
  alias Arkab.Transport.Fake

  @address 14_678

  @recorded ~w(
    85000e72562f161f7c03037c0441
    85000b72562e20027c082c
    85000c72561b0200007c087a
    85000a725610037c086e
    85000a725610117c087c
    8500097256037c085d
  )

  defmodule Away do
    @moduledoc """
    A loop whose board does not hear the next `n` questions put to it: a
    cable out, a board switched off, a line that lost them.
    """
    alias Arkab.Dgt.{Bus, Emulator}

    def handle({n, emulators}, bytes) do
      case Bus.decode_command(bytes) do
        {_name, address} when n > 0 and address != 0 ->
          {<<>>, {n - 1, emulators}}

        _other ->
          {said, emulators} = Emulator.handle(emulators, bytes)
          {said, {n, emulators}}
      end
    end
  end

  defp recorded_data do
    for hex <- @recorded do
      assert {[{@address, {:changes, data}}], <<>>} = Bus.parse(Base.decode16!(hex, case: :lower))
      data
    end
  end

  defp start_loop(name, device, opts \\ []) do
    port = "FAKE-WATCHDOG-#{name}"
    start_supervised!({Fake, port: port, device: device}, id: port)
    start_supervised!(Arkab.Drivers)

    {:ok, bus} =
      DgtBus.ensure(
        port,
        [transport: Fake, discover_ms: 60_000, reply_ms: 100, history_gap_ms: 100] ++ opts
      )

    DgtBus.attach(bus, @address, self(), @address)
    assert_receive {:driver, @address, {:history, _}}, 5_000
    port
  end

  defp board, do: Emulator.new(address: @address, bus?: true, serial: "14678", version: "4.2")

  defp memories(port),
    do: length(for {:from_start, @address} <- commands(Fake.written(port)), do: 1)

  defp commands(<<id, hi, lo, sum, rest::binary>>) when id >= 0x80,
    do: [Bus.decode_command(<<id, hi, lo, sum>>) | commands(rest)]

  defp commands(<<_byte, rest::binary>>), do: commands(rest)
  defp commands(<<>>), do: []

  test "the recorded answers carry 0x7C and no power-up" do
    for data <- recorded_data() do
      events = Bus.changes(data)
      assert :restarted in events
      refute :power_up in events
    end
  end

  test "a board heard throughout is not read again for its 0x7C, however often it writes one" do
    port = start_loop("HEARD", {Emulator, [board()]})

    for data <- recorded_data() do
      Fake.update(port, &Emulator.write_down(&1, @address, data))
      # Long enough for "what changed?" to fetch it, and for a memory to follow.
      Process.sleep(150)
    end

    refute_receive {:driver, @address, {:history, _}}, 600
    assert memories(port) == 1
  end

  test "a 0x7C after questions the board did not answer: its memory is read again" do
    port = start_loop("AWAY", {Away, {0, [board()]}})

    [data | _] = recorded_data()

    Fake.update(port, fn {_n, emulators} ->
      {<<>>, emulators} = Emulator.write_down(emulators, @address, data)
      {<<>>, {2, emulators}}
    end)

    assert_receive {:driver, @address, {:poll, :missed}}, 2_000
    assert_receive {:driver, @address, {:history, events}}, 3_000
    assert List.last(events) == :restarted
    refute_received {:driver, @address, :disconnected}
    assert memories(port) == 2
  end

  test "a watchdog that really went off, power-up and all, is read again" do
    port = start_loop("POWER", {Emulator, [board()]})

    Fake.update(port, &Emulator.watchdog(&1, @address))

    assert_receive {:driver, @address, {:history, events}}, 3_000
    assert [:restarted, :power_up | _scan] = Enum.drop_while(events, &(&1 != :restarted))
    assert memories(port) == 2
  end

  test "a board that was away long enough to be lost is read again when it comes back" do
    port = start_loop("LOST", {Away, {0, [board()]}}, absent_ms: 100)

    Fake.update(port, fn {_n, emulators} -> {<<>>, {8, emulators}} end)

    assert_receive {:driver, @address, :disconnected}, 3_000
    assert_receive {:driver, @address, :connected}, 3_000
    assert_receive {:driver, @address, {:history, _}}, 3_000
    assert memories(port) == 2
  end
end
