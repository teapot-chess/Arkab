defmodule Arkab.DgtBusTest do
  @moduledoc """
  Two boards on one loop, as the owner has them: an old one (firmware 1.9,
  address 6310, which is its serial number) and a new one (firmware 4.0,
  address 12799). Neither may be taken for the other, neither may be
  reported missing for the other's sake, and a board that answers a little
  late is a slow board, not an absent one.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arkab.Dgt.Emulator
  alias Arkab.Driver.DgtBus
  alias Arkab.Transport.Fake

  defmodule Slow do
    @moduledoc "A loop whose old board (the first) answers `ms` late."
    alias Arkab.Dgt.Emulator

    def handle({[old | others], ms}, bytes) do
      {slow, old} = Emulator.handle(old, bytes)
      {fast, others} = Emulator.handle(others, bytes)
      {[{:after, ms, slow}, fast], {[old | others], ms}}
    end
  end

  defmodule Mangled do
    @moduledoc "A loop whose old board's long answers arrive with a wrong last byte."
    alias Arkab.Dgt.Emulator

    def handle([old | others], bytes) do
      {said, old} = Emulator.handle(old, bytes)
      {fast, others} = Emulator.handle(others, bytes)
      {[mangle(said), fast], [old | others]}
    end

    defp mangle(said) when byte_size(said) > 20 do
      size = byte_size(said) - 1
      <<body::binary-size(^size), last>> = said
      body <> <<Bitwise.band(last + 1, 0x7F)>>
    end

    defp mangle(said), do: said
  end

  defp boards do
    [
      Emulator.new(address: 6310, serial: "06310", version: "1.9", bus?: true),
      Emulator.new(address: 12_799, serial: "00730", version: "4.0", bus?: true)
    ]
  end

  defp start_loop(device, name) do
    port = "FAKE-BUS-#{name}"
    start_supervised!({Fake, port: port, device: device}, id: port)

    start_supervised!(Arkab.Drivers)

    {:ok, bus} = DgtBus.ensure(port, transport: Fake, discover_ms: 60_000, reply_ms: 200)
    for address <- [6310, 12_799], do: DgtBus.attach(bus, address, self(), "#{port}##{address}")
    {port, bus}
  end

  defp stats(bus), do: Map.new(DgtBus.stats(bus), &{&1.address, &1})

  defp wait_for(fun, ms \\ 4_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn ->
      Process.sleep(25)
      fun.()
    end)
    |> Enum.find(&(&1 or System.monotonic_time(:millisecond) > deadline))
  end

  test "an old and a new board on one loop are two boards that both answer" do
    {port, bus} = start_loop({Emulator, boards()}, "TWO")

    assert wait_for(fn ->
             s = stats(bus)
             s[6310].answered > 30 and s[12_799].answered > 30
           end)

    s = stats(bus)
    assert s[6310].missed == 0
    assert s[12_799].missed == 0

    # The old board is known by its serial number, the new one by nothing
    # but its address; the ids are the port and the address.
    assert_received {:driver, id, {:info, %{firmware: "1.9", serial: "06310", loop_number: 6310}}}
    assert id == "#{port}#6310"
    assert_received {:driver, _, {:info, %{firmware: "4.0", loop_number: 12_799} = info}}
    refute Map.has_key?(info, :serial)
  end

  test "a board that answers inside its time is not reported missing" do
    {_port, bus} = start_loop({Slow, {boards(), 120}}, "SLOWISH")
    assert wait_for(fn -> stats(bus)[6310].answered > 5 end, 8_000)
    assert stats(bus)[6310].missed == 0
    assert stats(bus)[12_799].missed == 0
  end

  test "a board a little too slow is given the time it shows it needs" do
    log =
      capture_log(fn ->
        {_port, bus} = start_loop({Slow, {boards(), 260}}, "SLOW")
        assert wait_for(fn -> stats(bus)[6310].answered > 5 end, 15_000)
        # It missed while the loop found out, not for ever; the other never.
        # How many misses the finding out takes depends on how busy the
        # machine is; that it stops does not.
        learned = stats(bus)[6310].missed
        assert wait_for(fn -> stats(bus)[6310].answered > 15 end, 15_000)
        s = stats(bus)
        assert s[6310].missed == learned
        assert s[12_799].missed == 0
        assert s[6310].connected?
      end)

    assert log =~ "too late"
    assert log =~ "6310 did not answer"
  end

  test "a miss says what came back instead: nothing, or which bytes" do
    log =
      capture_log(fn ->
        {_port, bus} = start_loop({Mangled, boards()}, "MANGLED")
        assert wait_for(fn -> stats(bus)[6310].missed > 0 end, 8_000)
      end)

    assert log =~ ~r/6310 did not answer \w+ within \d+ ms: \d+ bytes came back/
    assert log =~ "damaged (bad checksum)"
  end

  test "a damaged answer goes into the capture, question and all, before the miss" do
    capture_log(fn ->
      {port, bus} = start_loop({Mangled, boards()}, "KEPT")
      id = "#{port}#6310"
      assert wait_for(fn -> stats(bus)[6310].missed > 0 end, 8_000)

      # In the order it happened: what was asked, what came back, no answer.
      kept =
        Stream.repeatedly(fn ->
          receive do
            {:driver, ^id, {:raw, _, _} = event} -> event
            {:driver, ^id, {:poll, :missed}} -> :missed
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)

      before = Enum.take_while(kept, &(&1 != :missed))
      assert [{:raw, :tx, asked}, {:raw, :rx, damaged}] = Enum.take(before, -2)
      assert {_kind, 6310} = Arkab.Dgt.Bus.decode_command(asked)
      assert {[{:bad_checksum, 6310} | _], _rest} = Arkab.Dgt.Bus.parse(damaged)
    end)
  end

  test "a board that says nothing leaves a miss and no bytes" do
    capture_log(fn ->
      # Only the new board is on the line; the old one's questions meet silence.
      {port, bus} = start_loop({Emulator, tl(boards())}, "SILENT")
      id = "#{port}#6310"
      assert wait_for(fn -> stats(bus)[6310].missed > 2 end, 8_000)
      assert_received {:driver, ^id, {:poll, :missed}}
      refute_received {:driver, ^id, {:raw, _, _}}
    end)
  end

  test "a long answer that dies on a zero byte is a line without DTR and RTS" do
    # The real one: a board dump (0x83, 70 bytes declared) that stopped after 13.
    cut = Base.decode16!("830046354f0203040506040300", case: :lower)

    assert Arkab.Dgt.Bus.dropped_mid_answer?(:board, cut)
    # Not the answer that was asked for, not cut short, not ending in zero, not a header.
    refute Arkab.Dgt.Bus.dropped_mid_answer?(:changes, cut)
    refute Arkab.Dgt.Bus.dropped_mid_answer?(:board, binary_part(cut, 0, 12))
    refute Arkab.Dgt.Bus.dropped_mid_answer?(:board, <<0x83, 0x00, 0x06, 1, 2, 0>>)
    refute Arkab.Dgt.Bus.dropped_mid_answer?(:board, <<0x83, 0x00>>)
    refute Arkab.Dgt.Bus.dropped_mid_answer?(:board, <<>>)
  end

  defmodule Wedged do
    @moduledoc "A loop that stops answering until reopened with `reset_lines: true`."
    alias Arkab.Dgt.Emulator

    def handle({boards, true}, _bytes), do: {<<>>, {boards, true}}

    def handle({boards, false}, bytes) do
      {said, boards} = Emulator.handle(boards, bytes)
      {said, {boards, false}}
    end
  end

  defmodule ResetTrackingTransport do
    @moduledoc false
    alias Arkab.Transport.Fake

    def open(port, opts) do
      if pid = :persistent_term.get({__MODULE__, port}, nil) do
        send(pid, {:transport_open, port, opts})
      end

      if Keyword.get(opts, :reset_lines, false) do
        Fake.update(port, fn {boards, _wedged?} -> {<<>>, {boards, false}} end)
      end

      Fake.open(port, opts)
    end

    def write(handle, data) do
      Fake.write(handle, data)
    end

    def close(handle), do: Fake.close(handle)
    def message(msg), do: Fake.message(msg)
  end

  test "a silent RX wedge reopens the transport with line reset and re-sends busmode" do
    port = "FAKE-BUS-SILENT"
    :persistent_term.put({ResetTrackingTransport, port}, self())
    on_exit(fn -> :persistent_term.erase({ResetTrackingTransport, port}) end)

    start_supervised!({Fake, port: port, device: {Wedged, {boards(), false}}}, id: port)
    start_supervised!(Arkab.Drivers)

    log =
      capture_log(fn ->
        {:ok, bus} =
          DgtBus.ensure(port,
            transport: ResetTrackingTransport,
            discover_ms: 60_000,
            reply_ms: 80,
            silence_reopen_ms: 250,
            silence_retry_ms: 60,
            silence_max_retry_ms: 200
          )

        for address <- [6310, 12_799],
            do: DgtBus.attach(bus, address, self(), "#{port}##{address}")

        board_id = "#{port}#6310"

        assert_receive {:transport_open, ^port, opts1}, 2_000
        refute Keyword.get(opts1, :reset_lines, false)
        assert_receive {:driver, ^board_id, :connected}, 3_000

        # Wedge the RX line so zero bus responses come back.
        Fake.update(port, fn {boards, _} -> {<<>>, {boards, true}} end)

        assert_receive {:driver, ^board_id, {:line_lost, %{why: :not_answering, detail: detail}}},
                       3_000

        assert detail =~ "silence"

        # Reopened with reset_lines: true, un-wedging the transport and re-entering busmode.
        assert_receive {:transport_open, ^port, opts2}, 3_000
        assert Keyword.get(opts2, :reset_lines) == true
        assert_receive {:driver, ^board_id, :connected}, 3_000
      end)

    assert log =~ "reopening UART and re-entering bus mode"
  end

  test "silence_retry_after uses exponential backoff with jitter within bounds" do
    for _ <- 1..20 do
      d1 = DgtBus.silence_retry_after(2_000, 30_000, 1)
      assert d1 in 1_500..2_500

      d2 = DgtBus.silence_retry_after(2_000, 30_000, 2)
      assert d2 in 3_000..5_000

      d10 = DgtBus.silence_retry_after(2_000, 30_000, 10)
      assert d10 in 22_500..30_000
    end
  end
end
