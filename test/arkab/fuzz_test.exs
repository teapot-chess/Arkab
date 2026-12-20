defmodule Arkab.FuzzTest do
  @moduledoc """
  Byte- and JSON-level fuzzing of the hardware protocol parsers, the bridge
  wire protocol and the PGN reader. Seeded PRNG so every failure reproduces.
  """

  use ExUnit.Case, async: true

  alias Arkab.{Board, Pgn}
  alias Arkab.Dgt.Bus
  alias Arkab.Dgt.Protocol, as: DgtProtocol
  alias Arkab.Protocol, as: BridgeProtocol

  defp rng(seed), do: :rand.seed_s(:exsss, {seed, seed * 3 + 1, seed * 7 + 2})

  defp rand_bytes(state, max_len) do
    {len, state} = :rand.uniform_s(max_len + 1, state)
    len = len - 1
    bytes = :crypto.strong_rand_bytes(0)

    {list, state} =
      Enum.map_reduce(1..max(len, 1), state, fn _, s ->
        {b, s} = :rand.uniform_s(256, s)
        {b - 1, s}
      end)

    bin = if len == 0, do: bytes, else: :erlang.list_to_binary(list)
    {bin, state}
  end

  defp mutate(bin, state) when byte_size(bin) == 0, do: rand_bytes(state, 32)

  defp mutate(bin, state) do
    {op, state} = :rand.uniform_s(4, state)
    size = byte_size(bin)

    case op do
      1 ->
        # Flip one byte.
        {idx, state} = :rand.uniform_s(size, state)
        {val, state} = :rand.uniform_s(256, state)
        idx = idx - 1
        <<pre::binary-size(^idx), _, post::binary>> = bin
        {<<pre::binary, val - 1, post::binary>>, state}

      2 ->
        # Truncate.
        {len, state} = :rand.uniform_s(size, state)
        {binary_part(bin, 0, len - 1), state}

      3 ->
        # Splice random bytes inside.
        {idx, state} = :rand.uniform_s(size + 1, state)
        {extra, state} = rand_bytes(state, 16)
        idx = idx - 1
        <<pre::binary-size(^idx), post::binary>> = bin
        {<<pre::binary, extra::binary, post::binary>>, state}

      4 ->
        # Concatenate a frame-start byte and noise.
        {extra, state} = rand_bytes(state, 24)
        {<<bin::binary, 0x80, extra::binary>>, state}
    end
  end

  describe "DGT single-board protocol parser" do
    test "never crashes on arbitrary or mutated byte streams" do
      seeds = [
        DgtProtocol.encode({:board, Board.start()}),
        DgtProtocol.encode({:field, 52, {:w, :p}}),
        DgtProtocol.encode(
          {:clock,
           %{white_ms: 300_000, black_ms: 299_000, running?: true, turn: :white, lever: :white}}
        ),
        DgtProtocol.encode({:serial, "06310"}),
        DgtProtocol.encode({:version, "1.9"}),
        DgtProtocol.encode({:bus_address, 6310}),
        DgtProtocol.encode({:ee_moves, <<0x7B, 0x41, 0x34, 0x70, 0x05, 0x00>>})
      ]

      Enum.reduce(1..300, rng(101), fn i, state ->
        {bytes, state} =
          if rem(i, 3) == 0 do
            rand_bytes(state, 128)
          else
            seed = Enum.at(seeds, rem(i, length(seeds)))
            mutate(seed, state)
          end

        {messages, rest} = DgtProtocol.parse(bytes)
        assert is_list(messages)
        assert is_binary(rest)

        Enum.reduce(messages, Board.start(), fn msg, board ->
          case DgtProtocol.apply_message(msg, board) do
            {:position, next} -> next
            _other -> board
          end
        end)

        state
      end)
    end
  end

  describe "DGT bus protocol parser" do
    test "never crashes on arbitrary or mutated frames, histories and commands" do
      seeds = [
        Bus.answer(:board, 6310, :binary.copy(<<0>>, 64)),
        Bus.answer(:clock, 6310, <<0x01, 0x30, 0x00, 0x01, 0x30, 0x00, 0x11>>),
        Bus.answer(:changes, 6310, Bus.field_event(52, nil) <> Bus.clock_event(:white, 60_000)),
        Bus.answer(:from_start, 12_799, <<0x7B, 0x6A, 0x7C, 0x41, 0x34, 0x6B>>),
        Bus.answer(:ping, 6310, <<>>),
        Bus.answer(:version, 6310, <<1, 9>>)
      ]

      Enum.reduce(1..300, rng(202), fn i, state ->
        {bytes, state} =
          if rem(i, 3) == 0 do
            rand_bytes(state, 160)
          else
            seed = Enum.at(seeds, rem(i, length(seeds)))
            mutate(seed, state)
          end

        {answers, rest} = Bus.parse(bytes)
        assert is_list(answers)
        assert is_binary(rest)
        assert is_list(Bus.changes(bytes))
        assert is_list(Bus.history(bytes))
        assert is_boolean(Bus.dropped_mid_answer?(:board, bytes))
        _ = Bus.decode_command(bytes)
        state
      end)
    end
  end

  describe "bridge JSON protocol" do
    test "rejects malformed event payloads without raising" do
      junk_values = [
        nil,
        true,
        false,
        0,
        -1,
        999_999_999_999_999_999_999,
        1.5,
        "",
        "abc",
        [],
        %{},
        %{"nested" => [1, 2]}
      ]

      bad_events = [
        %{"k" => "rx", "h" => 123},
        %{"k" => "tx", "h" => nil},
        %{"k" => "tx", "h" => ["ff"]},
        %{"k" => "pos", "b" => 123},
        %{"k" => "pos", "b" => nil},
        %{"k" => "clk", "w" => "not_int", "b" => 1000},
        %{"k" => "clk", "w" => -5, "b" => 1000},
        %{"k" => "clk", "w" => nil, "b" => nil},
        %{"k" => "hist", "h" => [%{"f" => 0, "p" => 99}]},
        %{"k" => "hist", "h" => [%{"f" => "0", "p" => "P"}]},
        %{"k" => "hist", "h" => [%{"c" => "white", "ms" => -1}]}
      ]

      for e <- bad_events do
        assert BridgeProtocol.decode_event(%{"s" => 1, "t" => 1, "id" => "COM3", "e" => e}) ==
                 {:error, :bad_event}
      end

      # Wrong value types inside info are dropped rather than passed through.
      assert {:ok, %{event: {:info, info}}} =
               BridgeProtocol.decode_event(%{
                 "s" => 1,
                 "t" => 1,
                 "id" => "COM3",
                 "e" => %{
                   "k" => "info",
                   "i" => %{
                     "serial" => 12345,
                     "bus_address" => "bad",
                     "clock" => "yes",
                     "loop" => ["bad"],
                     "firmware" => "1.9"
                   }
                 }
               })

      assert info == %{firmware: "1.9"}

      # Arbitrary combinations of junk leaves across every event kind never crash.
      kinds = [
        "pos",
        "clk",
        "st",
        "poll",
        "rx",
        "tx",
        "info",
        "hist",
        "game",
        "unknown",
        123,
        nil
      ]

      for k <- kinds, v1 <- junk_values, v2 <- Enum.take(junk_values, 5) do
        envelope = %{
          "s" => v1,
          "t" => v2,
          "id" => v1,
          "at" => v2,
          "e" => %{
            "k" => k,
            "w" => v1,
            "b" => v2,
            "h" => v1,
            "i" => v1,
            "g" => v1,
            "v" => v2,
            "n" => v1
          }
        }

        res = BridgeProtocol.decode_event(envelope)
        assert match?({:ok, _}, res) or res == {:error, :bad_event}
      end

      # Random raw strings to Protocol.decode/1.
      Enum.reduce(1..100, rng(303), fn _, state ->
        {bin, state} = rand_bytes(state, 96)
        res = BridgeProtocol.decode(bin)
        assert match?({:ok, _}, res) or res == {:error, :bad_frame}
        state
      end)
    end
  end

  describe "Arkab.Pgn fuzzing" do
    test "never crashes on arbitrary or mutated PGN text" do
      seed =
        ~s([Event "Test"]\n[White "A"]\n[Black "B"]\n\n1. e4 {[%clk 1:30:00.5]} e5 {[%clk 5:30]} 1-0\n)

      Enum.reduce(1..200, rng(404), fn i, state ->
        {text, state} =
          if rem(i, 2) == 0 do
            {b, s} = rand_bytes(state, 128)
            {Base.encode64(b), s}
          else
            {b, s} = mutate(seed, state)
            {if(String.valid?(b), do: b, else: seed), s}
          end

        res = Pgn.read(text)
        assert match?({:ok, _}, res) or res == {:error, :partial}
        state
      end)
    end
  end
end
