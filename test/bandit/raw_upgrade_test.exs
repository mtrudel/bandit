defmodule RawUpgradeTest do
  use ExUnit.Case, async: true
  use ServerHelpers
  use ReqHelpers
  use Machete

  setup :http_server

  setup do
    Process.register(self(), __MODULE__)
    :ok
  end

  # A ThousandIsland.Handler that echoes back everything it receives. It also notifies the
  # registered process named in its options, so that tests can observe the options it was
  # initialized with
  defmodule RawEchoHandler do
    @moduledoc false
    use ThousandIsland.Handler

    @impl ThousandIsland.Handler
    def handle_connection(_socket, opts) do
      case Keyword.get(opts, :notify) do
        nil -> :ok
        notify -> send(notify, {:raw_handler_connected, opts})
      end

      {:continue, opts}
    end

    @impl ThousandIsland.Handler
    def handle_data(data, socket, _state) do
      ThousandIsland.Socket.send(socket, data)
      {:continue, socket}
    end
  end

  # A handler that also exercises the GenServer message callbacks of a ThousandIsland.Handler:
  # it registers the connection process so that the test can call it and send it messages, and
  # echoes data, so that the test can check that the connection is still a raw byte stream
  # afterwards
  defmodule RawMessageHandler do
    @moduledoc false
    use ThousandIsland.Handler

    @impl ThousandIsland.Handler
    def handle_connection(_socket, opts) do
      Process.register(self(), :raw_message_handler)
      send(Keyword.fetch!(opts, :notify), {:raw_message_handler_connected, self()})
      {:continue, []}
    end

    @impl ThousandIsland.Handler
    def handle_data(data, socket, _state) do
      ThousandIsland.Socket.send(socket, data)
      {:continue, []}
    end

    @impl GenServer
    def handle_call(:ping, _from, {socket, state}) do
      {:reply, :pong, {socket, state}}
    end

    @impl GenServer
    def handle_info({:notify, pid}, {socket, state}) do
      send(pid, :notified)
      {:noreply, {socket, state}}
    end
  end

  # A handler that returns :infinity as its timeout, so that an idle upgraded connection is
  # never closed by the server's read timeout
  defmodule RawInfinityHandler do
    @moduledoc false
    use ThousandIsland.Handler

    @impl ThousandIsland.Handler
    def handle_connection(_socket, _opts), do: {:continue, [], :infinity}

    @impl ThousandIsland.Handler
    def handle_data(data, socket, _state) do
      ThousandIsland.Socket.send(socket, data)
      {:continue, [], :infinity}
    end
  end

  defmodule MyEchoWebSock do
    use NoopWebSock
    def handle_in({text, _opts}, state), do: {:push, {:text, text}, state}
  end

  def call(conn, _opts) do
    case conn.path_info do
      [] ->
        # SimpleWebSocketClient sends WebSocket upgrade requests to "/", with the WebSock
        # module passed as a query parameter
        conn
        |> Plug.Conn.fetch_query_params()
        |> upgrade_to_websocket()

      ["plain"] ->
        Plug.Conn.send_resp(conn, 200, "plain")

      ["raw"] ->
        conn
        |> Plug.Conn.put_resp_header("upgrade", "myproto")
        |> Plug.Conn.put_resp_header("connection", "Upgrade")
        |> Plug.Conn.upgrade_adapter(:raw, {RawEchoHandler, []})

      ["raw", "notify"] ->
        conn
        |> Plug.Conn.put_resp_header("upgrade", "myproto")
        |> Plug.Conn.put_resp_header("connection", "Upgrade")
        |> Plug.Conn.upgrade_adapter(:raw, {RawEchoHandler, [notify: __MODULE__]})

      ["raw", "messages"] ->
        conn
        |> Plug.Conn.put_resp_header("upgrade", "myproto")
        |> Plug.Conn.put_resp_header("connection", "Upgrade")
        |> Plug.Conn.upgrade_adapter(:raw, {RawMessageHandler, notify: __MODULE__})

      ["raw", "body"] ->
        conn
        |> Plug.Conn.put_resp_header("upgrade", "myproto")
        |> Plug.Conn.put_resp_header("connection", "Upgrade")
        |> Plug.Conn.upgrade_adapter(:raw, {RawEchoHandler, []})

      ["raw", "read_body"] ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)

        conn
        |> Plug.Conn.put_resp_header("upgrade", "myproto")
        |> Plug.Conn.put_resp_header("connection", "Upgrade")
        |> Plug.Conn.upgrade_adapter(:raw, {RawEchoHandler, []})

      ["raw", "infinite"] ->
        conn
        |> Plug.Conn.put_resp_header("upgrade", "myproto")
        |> Plug.Conn.put_resp_header("connection", "Upgrade")
        |> Plug.Conn.upgrade_adapter(:raw, {RawInfinityHandler, []})

      ["raw_unsupported"] ->
        raw_unsupported(conn)

      ["raw_malformed"] ->
        Plug.Conn.upgrade_adapter(conn, :raw, :not_a_tuple)
    end
  end

  defp upgrade_to_websocket(conn) do
    websock = conn.query_params["websock"] |> String.to_atom()
    Plug.Conn.upgrade_adapter(conn, :websocket, {websock, [], []})
  end

  # In actual use, it's the caller's responsibility to ensure the upgrade is valid before
  # calling upgrade_adapter; this mirrors the fallback an application would use when the
  # upgrade is rejected
  defp raw_unsupported(conn) do
    try do
      Plug.Conn.upgrade_adapter(conn, :raw, {RawEchoHandler, []})
    rescue
      e in ArgumentError -> Plug.Conn.send_resp(conn, 200, inspect(e))
    end
  end

  describe "raw upgrades" do
    test "sends a 101 with the headers the plug set, and hands the connection to the handler",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      # The plug controls the upgrade headers, and Bandit adds the date of its own accord
      assert headers[:date]
      assert headers[:upgrade] == "myproto"
      assert headers[:connection] == "Upgrade"

      # The 101 has no body, and nothing delimits one
      assert headers[:"content-length"] == nil
      assert headers[:"transfer-encoding"] == nil

      # The handler owns the connection from here on, and echoes everything it receives
      Transport.send(client, "hello")
      assert {:ok, "hello"} = Transport.recv(client, 5)

      Transport.send(client, "world")
      assert {:ok, "world"} = Transport.recv(client, 5)
    end

    test "delivers bytes that arrived with the request to the handler before later data",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      # The request and the first bytes of the upgraded protocol go out in a single write, so
      # that they are already in Bandit's read buffer by the time the upgrade happens
      Transport.send(client, [
        "GET /raw HTTP/1.1\r\n",
        "Host: server.example.com\r\n",
        "Upgrade: myproto\r\n",
        "Connection: Upgrade\r\n",
        "\r\n",
        "first"
      ])

      {_head, rest} = recv_upgrade_response(client)

      # The handler receives the bytes that arrived with the request first...
      assert recv_stream(client, 5, rest) == "first"

      # ...and only then bytes that are read from the socket afterwards
      Transport.send(client, "second")
      assert recv_stream(client, 6) == "second"
    end

    test "does not process data sent after the upgrade as an HTTP request", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      # A keepalive-enabled connection would parse this as the next request; the upgraded
      # handler instead echoes it back verbatim
      request = "GET / HTTP/1.1\r\nHost: server.example.com\r\n\r\n"
      Transport.send(client, request)
      assert recv_stream(client, byte_size(request)) == request
    end

    test "discards an unread content-length request body before the upgrade", context do
      client = SimpleHTTP1Client.tcp_client(context)

      # The request, its body, and the first bytes of the upgraded protocol go out in a
      # single write, and the plug never reads the body
      Transport.send(client, [
        "POST /raw/body HTTP/1.1\r\n",
        "Host: server.example.com\r\n",
        "Upgrade: myproto\r\n",
        "Connection: Upgrade\r\n",
        "Content-Length: 5\r\n",
        "\r\n",
        "hello",
        "first"
      ])

      {_head, rest} = recv_upgrade_response(client)

      # The handler receives only the bytes past the end of the body...
      assert recv_stream(client, 5, rest) == "first"

      # ...and later bytes in order
      Transport.send(client, "second")
      assert recv_stream(client, 6) == "second"
    end

    test "discards an unread chunked request body before the upgrade", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(client, [
        "POST /raw/body HTTP/1.1\r\n",
        "Host: server.example.com\r\n",
        "Upgrade: myproto\r\n",
        "Connection: Upgrade\r\n",
        "Transfer-Encoding: chunked\r\n",
        "\r\n",
        "5\r\n",
        "hello\r\n",
        "0\r\n",
        "\r\n",
        "first"
      ])

      {_head, rest} = recv_upgrade_response(client)

      assert recv_stream(client, 5, rest) == "first"

      Transport.send(client, "second")
      assert recv_stream(client, 6) == "second"
    end

    test "still upgrades when the plug reads the request body", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(client, [
        "POST /raw/read_body HTTP/1.1\r\n",
        "Host: server.example.com\r\n",
        "Upgrade: myproto\r\n",
        "Connection: Upgrade\r\n",
        "Content-Length: 5\r\n",
        "\r\n",
        "hello",
        "first"
      ])

      {_head, rest} = recv_upgrade_response(client)

      # The plug consumed the body; the handler receives only the bytes past it
      assert recv_stream(client, 5, rest) == "first"
    end

    @tag read_timeout: 100
    test "honours the timeout the handler returns across the switch", context do
      client = SimpleHTTP1Client.tcp_client(context)

      # The request and the first stream bytes go out in a single packet, so the first
      # handle_data call is made with buffered bytes
      Transport.send(client, [
        "GET /raw/infinite HTTP/1.1\r\n",
        "Host: server.example.com\r\n",
        "Upgrade: myproto\r\n",
        "Connection: Upgrade\r\n",
        "\r\n",
        "first"
      ])

      {_head, rest} = recv_upgrade_response(client)
      assert recv_stream(client, 5, rest) == "first"

      # The handler returned :infinity, so the connection survives well past the server's
      # 100ms read timeout
      Process.sleep(300)

      Transport.send(client, "second")
      assert recv_stream(client, 6) == "second"
    end

    @tag read_timeout: 100
    test "closes an idle upgraded connection when the handler returns no timeout", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      # The handler returned no timeout, so the connection's 100ms read timeout closes the
      # idle connection
      Process.sleep(300)

      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "passes the options given to upgrade_adapter to the handler", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw/notify", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:raw_handler_connected, [notify: __MODULE__]}, 500
    end

    test "emits HTTP telemetry on upgrade", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:telemetry, [:bandit, :request, :stop], measurements, metadata}, 500

      assert measurements
             ~> %{
               monotonic_time: integer(roughly: System.monotonic_time()),
               duration: integer(max: System.convert_time_unit(1, :second, :native)),
               req_header_end_time: integer(roughly: System.monotonic_time())
             }

      assert metadata
             ~> %{
               connection_telemetry_span_context: reference(),
               telemetry_span_context: reference(),
               conn: struct_like(Plug.Conn, path_info: ["raw"], status: 101),
               plug: {__MODULE__, []}
             }
    end

    @tag :capture_log
    test "rejects raw upgrades on HTTP/2", context do
      context =
        context
        |> https_server()
        |> Enum.into(context)

      [req: req] = req_h2_client(context)

      {:ok, response} = Req.get(req, url: "/raw")
      assert response.status == 500

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg =~ "** (ArgumentError) upgrade to raw not supported by Bandit.Adapter"
    end

    test "rejects raw upgrades on HTTP/1.0", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/raw_unsupported",
        ["Host: server.example.com"],
        "1.0"
      )

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert body =~ "upgrade to raw not supported by Bandit.Adapter"
    end

    test "forwards GenServer calls and messages to the handler", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw/messages", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      # The handler is registered once it has connected, so that the test can address it
      assert_receive {:raw_message_handler_connected, _pid}, 500

      assert GenServer.call(:raw_message_handler, :ping) == :pong

      send(:raw_message_handler, {:notify, self()})
      assert_receive :notified, 500

      # The connection is still a raw byte stream after the messages were handled
      Transport.send(client, "hello")
      assert {:ok, "hello"} = Transport.recv(client, 5)
    end

    @tag :capture_log
    test "rejects malformed raw upgrade arguments", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw_malformed", ["Host: server.example.com"])

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Raw upgrades require a {handler_module, handler_opts} tuple of arguments"
    end

    test "allows raw upgrades when websocket support is disabled", context do
      context =
        context
        |> http_server(websocket_options: [enabled: false])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/raw", [
        "Host: server.example.com",
        "Upgrade: myproto",
        "Connection: Upgrade"
      ])

      assert {:ok, "101 Switching Protocols", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      Transport.send(client, "hello")
      assert {:ok, "hello"} = Transport.recv(client, 5)
    end
  end

  describe "existing behavior" do
    test "does not affect ordinary requests", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/plain", ["Host: server.example.com"])
      assert {:ok, "200 OK", _headers, "plain"} = SimpleHTTP1Client.recv_reply(client)
    end

    test "does not affect WebSocket upgrades", context do
      client = SimpleWebSocketClient.tcp_client(context)

      SimpleWebSocketClient.http1_handshake(client, MyEchoWebSock)

      SimpleWebSocketClient.send_text_frame(client, "hello")
      assert {:ok, "hello"} = SimpleWebSocketClient.recv_text_frame(client)
    end
  end

  # Reads the upgrade response head, returning it along with any stream bytes that arrived
  # alongside it
  defp recv_upgrade_response(client, buffer \\ <<>>) do
    case Transport.recv(client, 0) do
      {:ok, chunk} ->
        buffer = buffer <> chunk

        if String.contains?(buffer, "\r\n\r\n") do
          [head, rest] = String.split(buffer, "\r\n\r\n", parts: 2)
          {head, rest}
        else
          recv_upgrade_response(client, buffer)
        end

      {:error, reason} ->
        flunk("Could not read the upgrade response: #{inspect(reason)}")
    end
  end

  # Reads exactly `size` bytes of post-upgrade stream data, accumulating across reads
  defp recv_stream(client, size, buffer \\ <<>>) do
    if byte_size(buffer) >= size do
      <<data::binary-size(^size), _rest::binary>> = buffer
      data
    else
      {:ok, chunk} = Transport.recv(client, 0)
      recv_stream(client, size, buffer <> chunk)
    end
  end
end
