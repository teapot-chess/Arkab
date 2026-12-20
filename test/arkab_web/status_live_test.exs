defmodule ArkabWeb.StatusLiveTest do
  @moduledoc """
  The page: servers with their dot and Remove, what waits, the ports, and
  the one field. Plus the promise to Alnasl: as a library, nothing starts.
  """

  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Arkab.{Bridge, FakeServer}

  @endpoint ArkabWeb.Endpoint

  setup do
    dir = Path.join(System.tmp_dir!(), "arkab-page-#{System.unique_integer([:positive])}")
    start_supervised!({Bridge, data_dir: dir, name: "hall", sources: [], web: true})
    on_exit(fn -> File.rm_rf!(dir) end)
    :ok
  end

  test "as a library, Arkab starts nothing of its own" do
    assert Application.get_env(:arkab, :role) == :library
    assert Supervisor.which_children(Arkab.Supervisor) == []
  end

  test "the join field says where in Alnasl the link comes from" do
    {:ok, view, _html} = live(build_conn(), "/")
    assert has_element?(view, "#join .note", "Halls, your hall, Bridges")
    assert has_element?(view, "#join .note", "Add a bridge")
  end

  test "the page joins a server from a pasted link, and removes it again" do
    server = FakeServer.start(codes: ["P"])
    {:ok, view, _html} = live(build_conn(), "/")

    assert has_element?(view, "#no-servers")
    assert has_element?(view, "#join-form")

    view |> form("#join-form", %{link: "not a link"}) |> render_submit()
    assert render_async(view, 5_000) =~ "not a join link"

    view |> form("#join-form", %{link: FakeServer.link(server, "P")}) |> render_submit()
    render_async(view, 5_000)
    send(view.pid, :refresh)
    assert has_element?(view, "#server-list li")

    [%{id: id}] = Arkab.Bridge.Store.servers()
    view |> element("#remove-#{id}") |> render_click()
    assert has_element?(view, "#no-servers")
  end

  test "a LiveChess export folder is added from the page, and listed with the ports" do
    folder = Path.join(System.tmp_dir!(), "arkab-page-lc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf!(folder) end)

    {:ok, view, _html} = live(build_conn(), "/")
    assert has_element?(view, "#folder-form")

    view |> form("#folder-form", %{folder: Path.join(folder, "nope")}) |> render_submit()
    assert has_element?(view, "#folder-message.error")

    view |> form("#folder-form", %{folder: folder}) |> render_submit()
    assert has_element?(view, "#folder-message.ok")
    assert has_element?(view, "#port-list li", "LiveChess")
    assert [%{"folder" => ^folder, "name" => "LiveChess"}] = Arkab.Bridge.Store.get("ports")

    # And stopped from the page, too.
    view |> element("#stop-folder-LiveChess") |> render_click()
    refute has_element?(view, "#stop-folder-LiveChess")
    assert Arkab.Bridge.Store.get("ports") == []
  end

  test "serial ports can be added, rescanned, and removed locally and board diagnostics are shown" do
    alias Arkab.Dgt.Emulator
    alias Arkab.Transport.Fake

    start_supervised!(
      {Fake,
       port: "FAKE-UI1",
       device:
         {Emulator,
          Emulator.new(
            serial: "09999",
            clock: %{white_ms: 60_000, black_ms: 60_000, running: :white, battery_low?: true}
          )}}
    )

    {:ok, view, _html} = live(build_conn(), "/")
    assert has_element?(view, "#add-port-FAKE-UI1")

    view |> element("#add-port-FAKE-UI1") |> render_click()
    assert has_element?(view, "#rescan-port-FAKE-UI1")
    assert has_element?(view, "#remove-port-FAKE-UI1")

    # Wait for the fake board to report poll stats.
    deadline = System.monotonic_time(:millisecond) + 8_000

    Enum.reduce_while(Stream.repeatedly(fn -> :tick end), nil, fn _, _ ->
      send(view.pid, :refresh)
      html = render(view)

      if html =~ "board-polls-FAKE-UI1" do
        {:halt, :ok}
      else
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("diagnostics did not appear in time: #{html}")

        Process.sleep(100)
        {:cont, nil}
      end
    end)

    # Simulate low clock battery and a transport error reported by the driver.
    board_pid = Arkab.Bridge.Board.whereis("FAKE-UI1")
    send(board_pid, {:driver, "FAKE-UI1", {:info, %{clock_battery_low: true, error: ":eio"}}})
    _ = :sys.get_state(board_pid)
    send(view.pid, :refresh)

    assert has_element?(view, "#board-battery-FAKE-UI1", "Clock battery low")
    assert has_element?(view, "#board-error-FAKE-UI1", ":eio")
    assert has_element?(view, "#board-polls-FAKE-UI1", "ok")

    # Local rescan and remove buttons work.
    view |> element("#rescan-port-FAKE-UI1") |> render_click()
    assert has_element?(view, "#port-FAKE-UI1")

    view |> element("#remove-port-FAKE-UI1") |> render_click()
    assert has_element?(view, "#add-port-FAKE-UI1")
  end

  test "a newer version is offered, with its size, and Later puts it away" do
    Arkab.Updates.Checker.put(%{
      version: "9.9.9",
      tag: "v9.9.9",
      url: "https://example.test/releases/tag/v9.9.9",
      asset: "arkab-linux-x86_64.tar.gz",
      size: 31_457_280,
      no_build: false
    })

    on_exit(fn -> :persistent_term.erase({Arkab.Updates.Checker, :available}) end)

    {:ok, view, _html} = live(build_conn(), "/")
    assert has_element?(view, "#update")
    assert render(view) =~ "9.9.9"
    assert render(view) =~ "30.0 MB"
    # A copy that is not installed updates by hand: a link, no button.
    assert has_element?(view, "#update-link")
    refute has_element?(view, "#update-button")

    view |> element("#update-later") |> render_click()
    refute has_element?(view, "#update")
  end

  describe "from another machine on the network" do
    defp lan do
      Plug.Test.put_peer_data(build_conn(), %{
        address: {192, 168, 1, 23},
        port: 50_000,
        ssl_cert: nil
      })
    end

    test "the page is not shown at all: the door comes first" do
      server = FakeServer.start(codes: ["P"])
      {:ok, _id} = Bridge.join(FakeServer.link(server, "P"))

      assert redirected_to(get(lan(), "/")) == "/unlock"
      assert {:error, {:redirect, %{to: "/unlock"}}} = live(lan(), "/")
    end

    test "the door speaks Dutch too" do
      conn =
        lan()
        |> post("/lang/nl")
        |> recycle()
        |> Plug.Test.put_peer_data(%{address: {10, 0, 0, 4}, port: 1, ssl_cert: nil})
        |> get("/unlock")

      assert html_response(conn, 200) =~ "Deze brug ontgrendelen"
    end

    test "a loopback peer behind a proxy header is not this machine" do
      conn = build_conn() |> Plug.Conn.put_req_header("x-forwarded-for", "203.0.113.9")
      assert {:error, {:redirect, %{to: "/unlock"}}} = live(conn, "/")
    end

    # The socket only sees `x-` headers; these two it would never see.
    for header <- ["forwarded", "cf-connecting-ip"] do
      test "a loopback peer behind a `#{header}` header is not this machine" do
        conn = build_conn() |> Plug.Conn.put_req_header(unquote(header), "for=203.0.113.9")
        assert {:error, {:redirect, %{to: "/unlock"}}} = live(conn, "/")
      end
    end

    test "without the HTTP request's verdict the socket is not this machine" do
      socket = %Phoenix.LiveView.Socket{
        private: %{connect_info: %{peer_data: %{address: {127, 0, 0, 1}}, x_headers: []}}
      }

      refute ArkabWeb.Local.local_socket?(socket, %{})
      assert ArkabWeb.Local.local_socket?(socket, %{"arkab_local" => true})

      no_view = put_in(socket.private.connect_info.x_headers, nil)
      refute ArkabWeb.Local.local_socket?(no_view, %{"arkab_local" => true})
    end

    test "this machine gets the page and the controls" do
      {:ok, view, _html} = live(build_conn(), "/")
      refute has_element?(view, "#unlocked")
      assert has_element?(view, "#join-form")
    end
  end
end
