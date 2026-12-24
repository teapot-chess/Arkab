defmodule Arkab.LinkFailoverTest do
  @moduledoc """
  WebSocket link resilience: handshake timeout, jittered backoff, backup URL
  failover, and server-sent redirect without losing `acked`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arkab.{Bridge, FakeServer}
  alias Arkab.Bridge.{Link, Store}

  setup do
    dir = Path.join(System.tmp_dir!(), "arkab-link-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp eventually(fun, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait(fun, deadline)
  end

  defp wait(fun, deadline) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("it did not happen in time")
        Process.sleep(20)
        wait(fun, deadline)

      value ->
        value
    end
  end

  test "jitter_backoff stays within ±25% of base delay" do
    for _ <- 1..50 do
      assert Link.jitter_backoff(1_000) in 750..1_250
      assert Link.jitter_backoff(30_000) in 22_500..37_500
    end
  end

  test "handshake timeout drops a silent server and reconnects once it welcomes", %{dir: dir} do
    before = Application.get_env(:arkab, :link_handshake_timeout_ms)
    Application.put_env(:arkab, :link_handshake_timeout_ms, 200)

    on_exit(fn ->
      if before,
        do: Application.put_env(:arkab, :link_handshake_timeout_ms, before),
        else: Application.delete_env(:arkab, :link_handshake_timeout_ms)
    end)

    server = FakeServer.start(codes: ["A"], welcome?: false)
    start_supervised!({Bridge, data_dir: dir, name: "hall", sources: []}, id: Bridge)

    log =
      capture_log(fn ->
        {:ok, _id} = Bridge.join(FakeServer.link(server, "A"))

        eventually(fn ->
          case Bridge.status().servers do
            [%{up?: false, error: "handshake timed out"}] -> true
            _ -> false
          end
        end)

        # Now let the server answer `welcome`: the reconnect succeeds.
        FakeServer.set(server, :welcome?, true)

        eventually(fn ->
          match?([%{up?: true, error: nil}], Bridge.status().servers)
        end)
      end)

    assert log =~ "timed out"
  end

  test "backup_url failover connects to spare without resetting acked", %{dir: dir} do
    spare = FakeServer.start(codes: ["B"])
    spare_url = "ws://127.0.0.1:#{spare.port}/bridge/link"
    primary = FakeServer.start(codes: ["A"], backup_url: spare_url)
    # Share the bridge key with the spare (as Litestream-replicated DB does).
    FakeServer.set(spare, :key, FakeServer.get(primary, :key))

    start_supervised!({Bridge, data_dir: dir, name: "hall", sources: []}, id: Bridge)
    {:ok, id} = Bridge.join(FakeServer.link(primary, "A"))
    eventually(fn -> match?([%{up?: true}], Bridge.status().servers) end)

    # Queue and ACK a few events on primary.
    for t <- 1..5, do: Store.append("COM3", t, nil, :connected)
    Store.sync()
    eventually(fn -> FakeServer.get(primary, :seen) == 5 end)
    eventually(fn -> Store.server(id).acked == 5 end)

    # Simulate spare restored from Litestream snapshot at seq 3 (2 events behind).
    FakeServer.set(spare, :seen, 3)

    capture_log(fn ->
      FakeServer.down(primary)

      # Link fails over to spare and resends retained events 4..5!
      eventually(fn -> FakeServer.get(spare, :sockets) != [] end, 15_000)
      eventually(fn -> FakeServer.seqs(spare) == [4, 5] end, 15_000)
    end)

    assert Store.server(id).acked == 5
    assert [%{up?: true, active_url: ^spare_url}] = Bridge.status().servers
  end

  # The spare's copy is a little old and the failover took a while: what it
  # has not had is older than the bridge keeps confirmed events for. It is
  # waiting for a server again, so nothing of it may go before it is sent.
  test "a long resend to a spare is whole, however old its events are", %{dir: dir} do
    spare = FakeServer.start(codes: ["B"])
    spare_url = "ws://127.0.0.1:#{spare.port}/bridge/link"
    primary = FakeServer.start(codes: ["A"], backup_url: spare_url)
    FakeServer.set(spare, :key, FakeServer.get(primary, :key))

    start_supervised!({Bridge, data_dir: dir, name: "hall", sources: []}, id: Bridge)
    {:ok, id} = Bridge.join(FakeServer.link(primary, "A"))
    eventually(fn -> match?([%{up?: true}], Bridge.status().servers) end)

    # More than fits in flight at once (1000).
    for t <- 1..3_000, do: Store.append("COM3", t, nil, :connected)
    Store.sync()
    eventually(fn -> Store.server(id).acked == 3_000 end)

    FakeServer.set(spare, :seen, 100)

    capture_log(fn ->
      FakeServer.down(primary)
      age(dir, 3_600_000)
      eventually(fn -> FakeServer.get(spare, :seen) == 3_000 end, 20_000)
    end)

    assert Enum.to_list(101..3_000) -- FakeServer.seqs(spare) == []
    assert Store.server(id).acked == 3_000
  end

  # Everything in the queue file happened `ms` earlier than it says.
  defp age(dir, ms) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(dir, "arkab.db"))
    Exqlite.Sqlite3.set_busy_timeout(db, 5_000)
    :ok = Exqlite.Sqlite3.execute(db, "UPDATE events SET stored_at = stored_at - #{ms}")
    Exqlite.Sqlite3.close(db)
  end

  test "redirect frame switches URL without resetting acked", %{dir: dir} do
    spare = FakeServer.start(codes: ["B"])
    spare_url = "ws://127.0.0.1:#{spare.port}/bridge/link"
    primary = FakeServer.start(codes: ["A"])
    FakeServer.set(spare, :key, FakeServer.get(primary, :key))

    start_supervised!({Bridge, data_dir: dir, name: "hall", sources: []}, id: Bridge)
    {:ok, id} = Bridge.join(FakeServer.link(primary, "A"))
    eventually(fn -> match?([%{up?: true}], Bridge.status().servers) end)

    for t <- 1..4, do: Store.append("COM3", t, nil, :connected)
    Store.sync()
    eventually(fn -> Store.server(id).acked == 4 end)

    FakeServer.set(spare, :seen, 4)

    capture_log(fn ->
      FakeServer.push(primary, %{"type" => "redirect", "url" => spare_url})
      eventually(fn -> FakeServer.get(spare, :sockets) != [] end, 10_000)
    end)

    # New event goes to spare, acked was never reset.
    Store.append("COM3", 5, nil, :disconnected)
    Store.sync()
    eventually(fn -> FakeServer.seqs(spare) == [5] end, 10_000)
    assert Store.server(id).url == spare_url
    assert Store.server(id).acked == 5
  end
end
