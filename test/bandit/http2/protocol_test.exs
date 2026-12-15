defmodule HTTP2ProtocolTest do
  use ExUnit.Case, async: true
  use ServerHelpers
  use Machete

  import Bitwise

  setup :https_server

  describe "frame splitting / merging" do
    test "it should handle cases where the request arrives in small chunks", context do
      socket = SimpleH2Client.tls_client(context)

      # Send connection preface, client settings & ping frame one byte at a time
      ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" <>
         <<0, 0, 0, 4, 0, 0, 0, 0, 0>> <> <<0, 0, 8, 6, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8>>)
      |> Stream.unfold(fn
        <<>> -> nil
        <<byte::binary-size(2), rest::binary>> -> {byte, rest}
      end)
      |> Enum.each(fn byte -> Transport.send(socket, byte) end)

      assert {:ok, :settings, 0, 0, <<0, 3, 0, 0, 1, 244, 0, 6, 0, 4, 0, 0>>} ==
               SimpleH2Client.recv_frame(socket)

      assert {:ok, :settings, 1, 0, <<>>} == SimpleH2Client.recv_frame(socket)
      assert {:ok, :ping, 1, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>} == SimpleH2Client.recv_frame(socket)
    end

    test "it should handle cases where multiple frames arrive in the same packet", context do
      socket = SimpleH2Client.tls_client(context)

      # Send connection preface, client settings & ping frame all in one
      Transport.send(
        socket,
        "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" <>
          <<0, 0, 0, 4, 0, 0, 0, 0, 0>> <> <<0, 0, 8, 6, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8>>
      )

      assert {:ok, :settings, 0, 0, <<0, 3, 0, 0, 1, 244, 0, 6, 0, 4, 0, 0>>} ==
               SimpleH2Client.recv_frame(socket)

      assert {:ok, :settings, 1, 0, <<>>} == SimpleH2Client.recv_frame(socket)
      assert {:ok, :ping, 1, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>} == SimpleH2Client.recv_frame(socket)
    end
  end

  describe "errors and unexpected frames" do
    test "it should silently ignore client closes", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      SimpleH2Client.send_goaway(socket, 0, 0)
      Transport.close(socket)
      Process.sleep(100)
    end

    test "it should not log an error if the client aborts the connection during init " <>
           "(https://github.com/mtrudel/bandit/issues/647)",
         context do
      # Force an abortive close (RST) rather than a graceful one, since it's an abortive close
      # that can surface conn_data/peer_data errors as a posix reason other than :closed. Race
      # this against connection init by closing as soon as the TLS handshake completes, before
      # sending any HTTP/2 bytes.
      socket = Transport.tls_client(context, ["h2"], linger: {true, 0})
      Transport.close(socket)
      Process.sleep(100)

      refute_receive {:log, %{level: :error}}
    end

    @tag :capture_log
    test "it should ignore unknown frame types", context do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_frame(socket, 254, 0, 0, <<>>)
      assert SimpleH2Client.connection_alive?(socket)

      # We can't match on the entire message since it's ordered differently on different OTPs
      assert_receive {:log, %{level: :warning, msg: {:string, msg}}}, 500
      assert msg =~ "Unknown frame"
    end

    @tag :capture_log
    test "it should shut down the connection gracefully and log when encountering a connection error",
         context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      # Send a bogus SETTINGS frame
      SimpleH2Client.send_frame(socket, 4, 0, 1, <<>>)
      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) Invalid SETTINGS frame (RFC9113§6.5)"
    end

    @tag :capture_log
    test "closes with a compression error on a header block with invalid Huffman coding",
         context do
      socket = SimpleH2Client.setup_connection(context)

      # A HEADERS frame whose sole header field is a literal with a new name that is declared
      # as Huffman-coded (H=1) but whose 16 bits don't correspond to any valid Huffman code (a
      # real encoder never produces such output)
      header_block = <<0x40, 0x82, 0xFF, 0xFF, 0x00>>
      SimpleH2Client.send_frame(socket, 1, 0x05, 1, header_block)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 9}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Header decode error"
    end

    @tag :capture_log
    test "it should shut down the connection gracefully and log when encountering a connection error related to a stream",
         context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      # Send a WINDOW_UPDATE on an idle stream
      SimpleH2Client.send_window_update(socket, 1, 1234)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) Received WINDOW_UPDATE in idle state"
    end

    @tag :capture_log
    test "it should shut down the stream gracefully and log when encountering a stream error",
         context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      # Send trailers with pseudo headers
      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_headers(socket, 1, true, [{":path", "/foo"}], ctx)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Received trailers with pseudo headers"
    end

    @tag :capture_log
    test "stream errors are short logged by default", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      # Send trailers with pseudo headers
      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_headers(socket, 1, true, [{":path", "/foo"}], ctx)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Received trailers with pseudo headers"
    end

    @tag :capture_log
    test "StreamError exception includes correct stream_id for different stream IDs", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      port = context[:port]

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", port)

      {:ok, 1, false, _, _} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      # Send trailers with pseudo headers
      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 3, :post, "/echo", context.port)
      SimpleH2Client.send_headers(socket, 3, true, [{":path", "/foo"}], ctx)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 3, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 3}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Received trailers with pseudo headers"
    end

    @tag :capture_log
    test "stream errors are verbosely logged if so configured", context do
      context =
        context
        |> https_server(http_options: [log_protocol_errors: :verbose])
        |> Enum.into(context)

      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      # Send trailers with pseudo headers
      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_headers(socket, 1, true, [{":path", "/foo"}], ctx)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg =~ "** (Bandit.HTTP2.Errors.StreamError) Received trailers with pseudo headers"
      assert msg =~ "lib/bandit/pipeline.ex:"
    end

    test "stream errors are not logged if so configured", context do
      context =
        context
        |> https_server(http_options: [log_protocol_errors: false])
        |> Enum.into(context)

      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      # Send trailers with pseudo headers
      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_headers(socket, 1, true, [{":path", "/foo"}], ctx)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      refute_receive {:log, %{level: :error}}
    end

    test "it should shut down the connection after read timeout has been reached with no initial data sent",
         context do
      context = https_server(context, thousand_island_options: [read_timeout: 100])
      socket = SimpleH2Client.tls_client(context)
      Process.sleep(110)
      assert Transport.recv(socket, 0) == {:error, :closed}
    end

    test "it should shut down the connection after read timeout has been reached with no data sent",
         context do
      context = https_server(context, thousand_island_options: [read_timeout: 100])
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      Process.sleep(110)
      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 0}
    end

    @tag :capture_log
    test "returns a connection error if too many requests are sent", context do
      context = https_server(context, http_2_options: [max_requests: 3])
      socket = SimpleH2Client.setup_connection(context)
      port = context[:port]

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", port)

      {:ok, 1, false, _, recv_ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 3, :get, "/body_response", port, send_ctx)

      {:ok, 3, false, _, recv_ctx} = SimpleH2Client.recv_headers(socket, recv_ctx)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, true, "OK"}

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 5, :get, "/body_response", port, send_ctx)

      {:ok, 5, false, _, _recv_ctx} = SimpleH2Client.recv_headers(socket, recv_ctx)
      assert SimpleH2Client.recv_body(socket) == {:ok, 5, true, "OK"}

      {:ok, _send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 7, :get, "/body_response", port, send_ctx)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 5, 7}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Connection count exceeded"
    end

    @tag :capture_log
    test "max_requests zero does not put a limit", context do
      context = https_server(context, http_2_options: [max_requests: 0])
      socket = SimpleH2Client.setup_connection(context)
      port = context[:port]
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", port)
      {:ok, 1, false, _, _} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end
  end

  describe "settings exchange" do
    test "the server should send a SETTINGS frame at start of the connection", context do
      socket = SimpleH2Client.tls_client(context)
      Transport.send(socket, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")

      assert SimpleH2Client.recv_frame(socket) ==
               {:ok, :settings, 0, 0, <<0, 3, 0, 0, 1, 244, 0, 6, 0, 4, 0, 0>>}
    end

    test "the server advertises overridden default_local_settings in its initial SETTINGS frame",
         context do
      context =
        https_server(context,
          http_2_options: [default_local_settings: [max_header_list_size: 1000]]
        )

      socket = SimpleH2Client.tls_client(context)
      Transport.send(socket, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")

      assert SimpleH2Client.recv_frame(socket) ==
               {:ok, :settings, 0, 0, <<3::16, 500::32, 6::16, 1000::32>>}
    end

    test "the server respects SETTINGS_MAX_FRAME_SIZE as sent by the client", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      SimpleH2Client.exchange_client_settings(socket, <<5::16, 20_000::32>>)
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/send_50k", context.port)
      SimpleH2Client.recv_headers(socket)

      expected = String.duplicate("a", 20_000)
      assert {:ok, :data, 0, 1, ^expected} = SimpleH2Client.recv_frame(socket)
      assert {:ok, :data, 0, 1, ^expected} = SimpleH2Client.recv_frame(socket)
      expected = String.duplicate("a", 10_000)
      assert {:ok, :data, 1, 1, ^expected} = SimpleH2Client.recv_frame(socket)
    end

    def send_50k(conn) do
      conn |> send_resp(200, String.duplicate("a", 50_000))
    end

    test "sendfile streams in multiple DATA frames when max frame size allows large frames",
         context do
      size = 1_500_000

      tmp_path =
        Path.join(
          System.tmp_dir!(),
          "bandit-sendfile-large-#{System.unique_integer([:positive])}"
        )

      File.write!(tmp_path, :binary.copy(<<"a">>, size))
      :persistent_term.put({__MODULE__, :large_sendfile_path}, tmp_path)

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :large_sendfile_path})
        File.rm(tmp_path)
      end)

      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      SimpleH2Client.exchange_client_settings(
        socket,
        <<4::16, 3_000_000::32, 5::16, 2_000_000::32>>
      )

      SimpleH2Client.send_window_update(socket, 0, 3_000_000)
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/sendfile_large_chunked", context.port)

      assert {:ok, 1, false, [{":status", "200"} | _], _ctx} =
               SimpleH2Client.recv_headers(socket)

      assert {:ok, 1, false, first} = SimpleH2Client.recv_body(socket)
      assert byte_size(first) > 0
      assert {:ok, 1, true, second} = SimpleH2Client.recv_body(socket)
      assert byte_size(second) > 0
    end

    def sendfile_large_chunked(conn) do
      path = :persistent_term.get({__MODULE__, :large_sendfile_path})
      send_file(conn, 200, path, 0, :all)
    end

    test "the server preserves existing settings which are NOT sent by the client", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)

      # Send a 20k max frame size setting change
      SimpleH2Client.exchange_client_settings(socket, <<5::16, 20_000::32>>)

      # Now send a 20 max concurrent streams setting change (this doesn't change any
      # of our behaviour since we don't respect this setting, but it demonstrates that
      # we do not overwrite existing settings)
      SimpleH2Client.exchange_client_settings(socket, <<3::16, 20::32>>)

      # We expect to see the 20k max frame setting stick around
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/send_50k", context.port)
      SimpleH2Client.recv_headers(socket)

      expected = String.duplicate("a", 20_000)
      assert {:ok, :data, 0, 1, ^expected} = SimpleH2Client.recv_frame(socket)
      assert {:ok, :data, 0, 1, ^expected} = SimpleH2Client.recv_frame(socket)
      expected = String.duplicate("a", 10_000)
      assert {:ok, :data, 1, 1, ^expected} = SimpleH2Client.recv_frame(socket)
    end
  end

  describe "DATA frames" do
    test "sends end of stream when there is a single data frame", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", context.port)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "2"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def body_response(conn) do
      conn |> send_resp(200, "OK")
    end

    test "writes out a response with deflate encoding if so negotiated", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "34"},
                {"content-encoding", "deflate"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "writes out a response with gzip encoding if so negotiated", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "writes out a response with x-gzip encoding if so negotiated", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "x-gzip"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "x-gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    # TODO Remove conditional once Erlang v28 is required
    if Code.ensure_loaded?(:zstd) do
      test "writes out a response with zstd encoding if so negotiated", context do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "GET"},
          {":path", "/send_big_body"},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"},
          {"accept-encoding", "zstd"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert {:ok, 1, false,
                [
                  {":status", "200"},
                  {"date", _date},
                  {"content-length", "19"},
                  {"content-encoding", "zstd"},
                  {"vary", "accept-encoding"},
                  {"cache-control", "max-age=0, private, must-revalidate"}
                ], _ctx} = SimpleH2Client.recv_headers(socket)

        expected =
          "a"
          |> String.duplicate(10_000)
          |> :zstd.compress()
          |> :erlang.iolist_to_binary()

        assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
      end
    end

    test "uses the first matching encoding in response_encodings", context do
      context =
        context
        |> https_server(http_options: [response_encodings: ~w(gzip x-gzip deflate)])
        |> Enum.into(context)

      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "foo, deflate, gzip"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "honors q-values in accept-encoding", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip;q=1.0,deflate;q=0.6,identity;q=0.3"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "treats a q=0 in accept-encoding as a refusal of that coding", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip;q=0, deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "34"},
                {"content-encoding", "deflate"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "does not encode if accept-encoding refuses all supported codings", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "zstd;q=0, gzip;q=0, x-gzip;q=0, deflate;q=0"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      # Assert that we did not try to compress the body
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "matches accept-encoding codings case insensitively", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "GZIP"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "honors a wildcard in accept-encoding", context do
      # The default response_encodings list is platform dependent (zstd joins it when the :zstd
      # module is available), so pin an explicit preference order to stay deterministic
      context =
        context
        |> https_server(http_options: [response_encodings: ~w(gzip x-gzip deflate)])
        |> Enum.into(context)

      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "*"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "treats a q=0 wildcard in accept-encoding as a refusal", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "*;q=0, deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "34"},
                {"content-encoding", "deflate"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "does not encode if accept-encoding only accepts identity", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "identity"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      # Assert that we did not try to compress the body
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "reads malformed q-values in accept-encoding leniently as acceptance", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip;q=huh"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "does not indicate content encoding or vary for 204 responses", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_204"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, true,
              [
                {":status", "204"},
                {"date", _date},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)
    end

    # RFC9110§15.4.5
    test "does not indicate content encoding but indicates vary for 304 responses", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_304"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, true,
              [
                {":status", "304"},
                {"date", _date},
                {"content-length", "5"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)
    end

    test "does not indicate content encoding but indicates vary for zero byte responses",
         context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_empty"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "0"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""}
    end

    def send_empty(conn) do
      conn
      |> send_resp(200, "")
    end

    test "writes out a response with deflate encoding for an iolist body", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_iolist_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "34"},
                {"content-encoding", "deflate"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "does no encoding if content-encoding header already present in response", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_content_encoding"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"content-encoding", "deflate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      # Assert that we did not try to compress the body
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "does no encoding if a strong etag is present in response", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_strong_etag"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"etag", "\"1234\""}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      # Assert that we did not try to compress the body
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "does content encoding if a weak etag is present in the response", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_weak_etag"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "46"},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"etag", "W/\"1234\""}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      expected = :zlib.gzip(String.duplicate("a", 10_000))

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, expected}
    end

    test "does no encoding if a malformed etag starting with W but not W/ is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_malformed_w_etag"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      # An etag of "Wonky" starts with "W" but is not a well-formed weak etag (RFC9110§8.8.1
      # requires the weak indicator to be "W/"), so it must be treated as a strong etag and
      # compression must be skipped, just as with a well-formed strong etag.
      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"etag", "Wonky"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      # Assert that we did not try to compress the body
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "does no encoding if cache-control: no-transform is present in the response", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_no_transform"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "no-transform"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      # Assert that we did not try to compress the body
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "does not duplicate an existing vary: accept-encoding header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_vary_accept_encoding"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false, resp_headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert {":status", "200"} in resp_headers
      assert {"content-encoding", "deflate"} in resp_headers
      assert Enum.count(resp_headers, &(elem(&1, 0) == "vary")) == 1
      assert {"vary", "accept-encoding"} in resp_headers
    end

    def send_vary_accept_encoding(conn) do
      conn
      |> put_resp_header("vary", "accept-encoding")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "does not duplicate an existing vary header regardless of its casing", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_vary_mixed_case"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false, resp_headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert {":status", "200"} in resp_headers
      assert {"content-encoding", "deflate"} in resp_headers
      assert Enum.count(resp_headers, &(elem(&1, 0) == "vary")) == 1
      assert {"vary", "Accept-Encoding"} in resp_headers
    end

    def send_vary_mixed_case(conn) do
      conn
      |> put_resp_header("vary", "Accept-Encoding")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "still adds vary: accept-encoding alongside an unrelated existing vary header",
         context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_vary_accept_language"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false, resp_headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert {":status", "200"} in resp_headers
      assert {"content-encoding", "deflate"} in resp_headers
      assert {"vary", "accept-language"} in resp_headers
      assert {"vary", "accept-encoding"} in resp_headers
    end

    def send_vary_accept_language(conn) do
      conn
      |> put_resp_header("vary", "accept-language")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "falls back to no encoding if no encodings provided", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "falls back to no encoding if no encodings match", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "a, b, c"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    test "falls back to no encoding if compression is disabled", context do
      context = https_server(context, http_options: [compress: false])

      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/send_big_body"},
        {":scheme", "https"},
        {":authority", "localhost:#{context[:port]}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    def send_big_body(conn) do
      conn
      |> put_resp_header("content-length", "10000")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    def send_iolist_body(conn) do
      conn
      |> send_resp(200, List.duplicate("a", 10_000))
    end

    def send_content_encoding(conn) do
      conn
      |> put_resp_header("content-encoding", "deflate")
      |> put_resp_header("content-length", "10000")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    def send_strong_etag(conn) do
      conn
      |> put_resp_header("etag", "\"1234\"")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    def send_weak_etag(conn) do
      conn
      |> put_resp_header("etag", "W/\"1234\"")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    def send_malformed_w_etag(conn) do
      conn
      |> put_resp_header("etag", "Wonky")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    def send_no_transform(conn) do
      conn
      |> put_resp_header("cache-control", "no-transform")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "sends expected content-length but no body for HEAD requests", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :head, "/send_big_body", context[:port])

      assert {:ok, 1, true,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)
    end

    test "replaces any incorrect provided content-length headers", context do
      context = https_server(context, http_options: [compress: false])

      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(
        socket,
        1,
        :get,
        "/send_incorrect_content_length",
        context[:port]
      )

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "10000"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 10_000)}
    end

    def send_incorrect_content_length(conn) do
      conn
      |> put_resp_header("content-length", "10001")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "sends no content-length header or body for 204 responses", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/send_204", context[:port])

      assert {:ok, 1, true,
              [
                {":status", "204"},
                {"date", _date},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)
    end

    def send_204(conn) do
      send_resp(conn, 204, "this is an invalid body")
    end

    test "sends content-length header but no body for 304 responses", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/send_304", context[:port])

      assert {:ok, 1, true,
              [
                {":status", "304"},
                {"date", _date},
                {"content-length", "5"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)
    end

    def send_304(conn) do
      send_resp(conn, 304, "abcde")
    end

    @tag read_timeout: 100
    test "sends headers but no body for a HEAD request to a file", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :head, "/send_file", context.port)

      assert {:ok, 1, true,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "6"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    def send_file(conn) do
      conn
      |> send_file(200, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
    end

    @tag read_timeout: 100
    test "sends no content-length header or body for a 204 request to a file", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/send_file_204", context.port)

      assert {:ok, 1, true,
              [
                {":status", "204"},
                {"date", _date},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    def send_file_204(conn) do
      conn
      |> send_file(204, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
    end

    @tag read_timeout: 100
    test "writes out headers but no body for a 304 request to a file", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/send_file_304", context.port)

      assert {:ok, 1, true,
              [
                {":status", "304"},
                {"date", _date},
                {"content-length", "6"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    def send_file_304(conn) do
      conn
      |> send_file(304, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
    end

    test "sends multiple DATA frames with last one end of stream when chunking", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/chunk_response", context.port)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "OK"}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "DOKEE"}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""}
    end

    test "deflate encodes multiple DATA frames when chunking", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/chunk_response"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-encoding", "deflate"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      {:ok, 1, false, chunk_1} = SimpleH2Client.recv_body(socket)
      {:ok, 1, false, chunk_2} = SimpleH2Client.recv_body(socket)
      {:ok, 1, false, chunk_3} = SimpleH2Client.recv_body(socket)
      assert {:ok, 1, true, ""} == SimpleH2Client.recv_body(socket)

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)

      inflated_body =
        :zlib.inflate(inflate_context, [chunk_1, chunk_2, chunk_3]) |> IO.iodata_to_binary()

      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == "OKDOKEE"
    end

    test "does not gzip encode DATA frames when chunking by default", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/chunk_response"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert {:ok, 1, false, "OK"} == SimpleH2Client.recv_body(socket)
      assert {:ok, 1, false, "DOKEE"} == SimpleH2Client.recv_body(socket)
    end

    test "gzip encodes multiple DATA frames when chunking", context do
      context =
        context
        |> https_server(http_options: [compress_chunked: true])
        |> Enum.into(context)

      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/chunk_response"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"accept-encoding", "gzip"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-encoding", "gzip"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      {:ok, 1, false, chunk_1} = SimpleH2Client.recv_body(socket)
      {:ok, 1, false, chunk_2} = SimpleH2Client.recv_body(socket)
      {:ok, 1, false, chunk_3} = SimpleH2Client.recv_body(socket)
      assert {:ok, 1, true, ""} == SimpleH2Client.recv_body(socket)

      # Each chunk is flushed, so it can be decoded without waiting for the rest of the body
      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context, 31)
      assert :zlib.inflate(inflate_context, chunk_1) |> IO.iodata_to_binary() == "OK"
      assert :zlib.inflate(inflate_context, chunk_2) |> IO.iodata_to_binary() == "DOKEE"
      assert :zlib.inflate(inflate_context, chunk_3) |> IO.iodata_to_binary() == ""
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)
    end

    # TODO Remove conditional once Erlang v29 is required
    if Code.ensure_loaded?(:zstd) and function_exported?(:zstd, :flush, 1) do
      test "zstd encodes multiple DATA frames when chunking", context do
        context =
          context
          |> https_server(http_options: [compress_chunked: true])
          |> Enum.into(context)

        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "GET"},
          {":path", "/chunk_response"},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"},
          {"accept-encoding", "zstd"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert {:ok, 1, false,
                [
                  {":status", "200"},
                  {"date", _date},
                  {"content-encoding", "zstd"},
                  {"vary", "accept-encoding"},
                  {"cache-control", "max-age=0, private, must-revalidate"}
                ], _ctx} = SimpleH2Client.recv_headers(socket)

        {:ok, 1, false, chunk_1} = SimpleH2Client.recv_body(socket)
        {:ok, 1, false, chunk_2} = SimpleH2Client.recv_body(socket)
        {:ok, 1, false, chunk_3} = SimpleH2Client.recv_body(socket)
        assert {:ok, 1, true, ""} == SimpleH2Client.recv_body(socket)

        # Each chunk is flushed, so it can be decoded without waiting for the rest of the body
        {:ok, zstd_context} = :zstd.context(:decompress)
        assert :zstd.stream(zstd_context, chunk_1) == {:continue, "OK"}
        assert :zstd.stream(zstd_context, chunk_2) == {:continue, "DOKEE"}
        assert :zstd.stream(zstd_context, chunk_3) == {:continue, ""}
      end
    end

    @tag read_timeout: 100
    test "does not write out a body for a chunked response to a HEAD request", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :head, "/chunk_response", context.port)

      assert {:ok, 1, true,
              [
                {":status", "200"},
                {"date", _date},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    def chunk_response(conn) do
      conn
      |> send_chunked(200)
      |> chunk("OK")
      |> elem(1)
      |> chunk("DOKEE")
      |> elem(1)
    end

    @tag read_timeout: 100
    test "does not write out a body for a chunked 204 response", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/chunk_204", context[:port])

      assert {:ok, 1, true,
              [
                {":status", "204"},
                {"date", _date},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    def chunk_204(conn) do
      conn
      |> send_chunked(204)
      |> chunk("This is invalid")
      |> elem(1)
    end

    @tag read_timeout: 100
    test "does not write out a body for a chunked 304 response", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/chunk_304", context[:port])

      assert {:ok, 1, true,
              [
                {":status", "304"},
                {"date", _date},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    def chunk_304(conn) do
      conn
      |> send_chunked(304)
      |> chunk("This is invalid")
      |> elem(1)
    end

    test "sends multiple DATA frames when sending iolist chunks", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/iolist_chunk_response", context.port)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "OK"}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "DOKEE"}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""}
    end

    def iolist_chunk_response(conn) do
      conn
      |> send_chunked(200)
      |> chunk(["OK"])
      |> elem(1)
      |> chunk(["DOKEE"])
      |> elem(1)
    end

    test "reads a zero byte body if none is sent", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/echo", context.port)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""}
    end

    def echo(conn) do
      {:ok, body, conn} = read_body(conn)
      conn |> send_resp(200, body)
    end

    @tag :capture_log
    test "rejects DATA frames received on an idle stream", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_body(socket, 1, true, "OK")

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Received DATA in idle state"
    end

    test "reads a one frame body if one frame is sent", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, true, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    test "reads a multi frame body if many frames are sent", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")
      SimpleH2Client.send_body(socket, 1, true, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OKOK"}
    end

    # `:length` caps the bytes in a body read, but the memory used to collect them must not also
    # grow with the number of DATA frames they were sent in. Each stream gets a heap limit well
    # below what collecting each one-byte frame as its own term uses, and is killed if the frames
    # are collected that way. The frames are interleaved across streams, one per stream per round,
    # so that no stream falls far enough behind for the connection to buffer its DATA for it.
    @tiny_frame_stream_count 16
    @tiny_frame_count 20_000

    test "reads bodies sent as many tiny DATA frames in bounded memory", context do
      socket = SimpleH2Client.setup_connection(context)
      stream_ids = Enum.map(1..@tiny_frame_stream_count, &(2 * &1 - 1))

      headers = [
        {":method", "POST"},
        {":path", "/read_tiny_frames_with_limited_heap"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      Enum.reduce(stream_ids, HPAX.new(4096), fn stream_id, ctx ->
        {:ok, ctx} = SimpleH2Client.send_headers(socket, stream_id, false, headers, ctx)
        ctx
      end)

      round = fn flags ->
        for stream_id <- stream_ids, do: <<1::24, 0::8, flags::8, 0::1, stream_id::31, ?x>>
      end

      for _ <- 1..(@tiny_frame_count - 1), do: Transport.send(socket, round.(0x00))
      Transport.send(socket, round.(0x01))

      assert recv_response_bodies(socket, MapSet.new(stream_ids), %{}) ==
               Map.new(stream_ids, &{&1, to_string(@tiny_frame_count)})
    end

    defp recv_response_bodies(socket, pending, bodies) do
      if MapSet.size(pending) == 0 do
        bodies
      else
        case SimpleH2Client.recv_frame(socket) do
          {:ok, :data, flags, stream_id, body} when (flags &&& 0x01) == 0x01 ->
            recv_response_bodies(
              socket,
              MapSet.delete(pending, stream_id),
              Map.put(bodies, stream_id, body)
            )

          {:ok, type, _flags, _stream_id, _body}
          when type in [:headers, :data, :window_update, :ping, :settings] ->
            recv_response_bodies(socket, pending, bodies)

          other ->
            SimpleH2Client.unexpected_frame!(other)
        end
      end
    end

    def read_tiny_frames_with_limited_heap(conn) do
      # 50k words (400 KB on a 64-bit VM). Collecting #{@tiny_frame_count} one-byte frames as
      # separate terms takes more than twice this; collecting them into one binary takes a small
      # part of it, since large binaries are stored off the process heap
      Process.flag(:max_heap_size, %{size: 50_000, kill: true, error_logger: false})
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == String.duplicate("x", @tiny_frame_count)
      send_resp(conn, 200, to_string(byte_size(body)))
    end

    # Success case for content-length as defined in https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3-2.5
    test "reads a content-length with multiple content-lengths encoded body properly", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/expect_body_with_multiple_content_length"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "8000,8000,8000"}
      ]

      SimpleH2Client.send_headers(socket, 1, false, headers)
      SimpleH2Client.send_body(socket, 1, true, String.duplicate("a", 8_000))

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def expect_body_with_multiple_content_length(conn) do
      assert Plug.Conn.get_req_header(conn, "content-length") == ["8000,8000,8000"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == String.duplicate("a", 8_000)
      send_resp(conn, 200, "OK")
    end

    # Error case for content-length as defined in https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3-2.5
    @tag :capture_log
    test "returns a stream error if content length contains non-matching values", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/expect_body_with_multiple_content_length"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "8000,8001,8000"}
      ]

      SimpleH2Client.send_headers(socket, 1, false, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) invalid content-length header (RFC9112§6.3.5)"
    end

    @tag :capture_log
    test "returns a stream error if sent content-length is negative", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/echo"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "-321"}
      ]

      SimpleH2Client.send_headers(socket, 1, false, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) invalid content-length header (RFC9112§6.3.5)"
    end

    @tag :capture_log
    test "returns a stream error if sent content length is non-integer", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/echo"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "foo"}
      ]

      SimpleH2Client.send_headers(socket, 1, false, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) invalid content-length header (RFC9112§6.3.5)"
    end

    @tag :capture_log
    test "returns a stream error if sent content-length doesn't match sent data", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/echo"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "3"}
      ]

      SimpleH2Client.send_headers(socket, 1, false, headers)
      SimpleH2Client.send_body(socket, 1, false, "OK")
      SimpleH2Client.send_body(socket, 1, true, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Received END_STREAM with byte still pending"
    end

    @tag :capture_log
    test "returns a stream error if HEADERS ends a request before its content-length", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/echo"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "3"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Received END_STREAM with byte still pending"
    end

    test "accepts a zero content-length when HEADERS ends the request", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "POST"},
        {":path", "/echo"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"content-length", "0"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""}
    end

    @tag :capture_log
    test "rejects DATA frames received on a zero stream id", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_body(socket, 0, true, "OK")

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) DATA frame with zero stream_id (RFC9113§6.1)"
    end

    @tag :capture_log
    test "rejects DATA frames received on an invalid stream id", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_body(socket, 2, true, "OK")

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Received invalid stream identifier"
    end
  end

  describe "stream process lifecycle" do
    setup do
      Process.register(self(), __MODULE__)
      :ok
    end

    def abnormal_exit_stream(conn) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "hello\n")
      send(__MODULE__, {:abnormal_stream_pid, self()})
      Process.sleep(:infinity)
      conn
    end

    defp assert_stream_reset_on_exit(context, exit_reason) do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/abnormal_exit_stream", context[:port])

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert {:ok, 1, false, "hello\n"} = SimpleH2Client.recv_body(socket)
      assert_receive {:abnormal_stream_pid, plug_pid}, 1_000

      Process.exit(plug_pid, exit_reason)

      assert SimpleH2Client.recv_rst_stream(socket) ==
               {:ok, 1, Bandit.HTTP2.Errors.internal_error()}

      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :stream_process_lifecycle
    test "a killed stream process sends RST_STREAM before it is removed", context do
      assert_stream_reset_on_exit(context, :kill)
    end

    @tag :stream_process_lifecycle
    test "a shut down stream process sends RST_STREAM before it is removed", context do
      assert_stream_reset_on_exit(context, :shutdown)
    end
  end

  # GHSA-xj8g-532w-jv94: a stream blocked writing against the *connection* send window used to
  # sit in a `GenServer.call(connection_pid, ..., :infinity)` that neither RST_STREAM nor any
  # timeout could release, pinning the stream process (and any resources its Plug held) forever.
  describe "connection send window blocking (GHSA-xj8g-532w-jv94)" do
    setup do
      Process.register(self(), __MODULE__)
      :ok
    end

    def blocking_test(conn) do
      data = String.duplicate("a", 10_000)

      send(__MODULE__, {:plug_ready, self()})
      receive do: (:go -> :ok)

      conn = send_chunked(conn, 200)

      conn =
        Enum.reduce(1..6, conn, fn _i, conn ->
          {:ok, conn} = chunk(conn, data)
          conn
        end)

      send(__MODULE__, {:blocking_chunk_started, self()})

      case chunk(conn, data) do
        {:ok, conn} ->
          send(__MODULE__, {:blocking_chunk_returned, self()})
          conn

        {:error, reason} ->
          send(__MODULE__, {:blocking_chunk_error, self(), reason})
          conn
      end
    end

    # Grants a generous stream-level window (so the default 65_535 byte connection window is the
    # one that ends up blocking) and drives the plug until it is stuck mid-write, with 4_465 bytes
    # of its 7th 10_000 byte chunk still unsent
    defp start_blocked_stream(socket, context) do
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/blocking_test", context[:port])

      assert_receive {:plug_ready, plug_pid}, 1_000

      SimpleH2Client.send_window_update(socket, 1, 1_000_000)

      # The window update is only observable once the plug produces frames, so let the connection
      # process apply it before any body is written
      Process.sleep(100)
      send(plug_pid, :go)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      Enum.each(1..6, fn _i -> SimpleH2Client.recv_body(socket) end)
      assert {:ok, 1, false, chunk} = SimpleH2Client.recv_body(socket)
      assert byte_size(chunk) == 5_535

      assert_receive {:blocking_chunk_started, ^plug_pid}, 1_000
      refute_receive {:blocking_chunk_returned, ^plug_pid}, 500

      plug_pid
    end

    @tag :capture_log
    test "RST_STREAM releases a stream blocked on the connection send window", context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      plug_pid = start_blocked_stream(socket, context)
      ref = Process.monitor(plug_pid)

      SimpleH2Client.send_rst_stream(socket, 1, Bandit.HTTP2.Errors.cancel())

      assert_receive {:blocking_chunk_error, ^plug_pid, :closed}, 1_000
      assert_receive {:DOWN, ^ref, :process, ^plug_pid, _reason}, 1_000
    end

    @tag :slow
    @tag :capture_log
    @tag timeout: 120_000
    test "a stream blocked on the connection send window is eventually released even when kept alive by PINGs",
         context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      plug_pid = start_blocked_stream(socket, context)
      ref = Process.monitor(plug_pid)

      # Well past the timeout that now bounds a connection-window block; a send-only keepalive so
      # we don't consume the frame the final assertion below relies on
      ping_until(socket, 16_000)

      assert_receive {:blocking_chunk_error, ^plug_pid,
                      "Timeout waiting for space in the connection send_window"},
                     1_000

      assert_receive {:DOWN, ^ref, :process, ^plug_pid, _reason}, 1_000
    end

    # The bound on a blocked send is progress based; a peer which only dribbles out window
    # increments (or sends frames that grant none at all) must not be able to keep resetting it
    for {name, frame} <- [
          {"WINDOW_UPDATE", {8, <<0::1, 1::31>>}},
          {"empty SETTINGS", {4, <<>>}}
        ] do
      @trickle_frame frame

      @tag :slow
      @tag :capture_log
      @tag timeout: 120_000
      test "a stream blocked on the connection send window is not kept alive by a #{name} trickle",
           context do
        context = https_server(context, thousand_island_options: [read_timeout: 2_000])
        socket = SimpleH2Client.setup_connection(context)

        plug_pid = start_blocked_stream(socket, context)
        ref = Process.monitor(plug_pid)

        {type, body} = @trickle_frame
        send_until(socket, 16_000, fn -> SimpleH2Client.send_frame(socket, type, 0, 0, body) end)

        assert_receive {:blocking_chunk_error, ^plug_pid,
                        "Timeout waiting for space in the connection send_window"},
                       1_000

        assert_receive {:DOWN, ^ref, :process, ^plug_pid, _reason}, 1_000
      end
    end

    @tag :slow
    @tag :capture_log
    @tag timeout: 120_000
    test "a stream blocked on the stream send window is not kept alive by a WINDOW_UPDATE trickle",
         context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      # A 5 byte per-stream window, so that it is the stream window which blocks
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 5::32>>)

      SimpleH2Client.send_simple_headers(
        socket,
        1,
        :get,
        "/stream_window_blocking_test",
        context[:port]
      )

      assert_receive {:plug_ready, plug_pid}, 1_000
      ref = Process.monitor(plug_pid)
      send(plug_pid, :go)

      assert_receive {:blocking_chunk_started, ^plug_pid}, 1_000
      refute_receive {:blocking_chunk_returned, ^plug_pid}, 100

      send_until(socket, 16_000, fn -> SimpleH2Client.send_window_update(socket, 1, 1) end)

      assert_receive {:blocking_chunk_error, ^plug_pid,
                      "Timeout waiting for space in the send_window"},
                     1_000

      assert_receive {:DOWN, ^ref, :process, ^plug_pid, _reason}, 1_000
    end

    # The flip side of the above: a slow client which is nevertheless draining a large send at
    # a reasonable rate must be allowed to finish, even though it takes much longer than the bound
    @tag :slow
    @tag :capture_log
    @tag timeout: 120_000
    test "a stream blocked on the connection send window is not cut off while the client keeps draining it",
         context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/slow_drain_test", context[:port])
      assert_receive {:plug_ready, plug_pid}, 1_000
      SimpleH2Client.send_window_update(socket, 1, 1_000_000)
      Process.sleep(100)
      send(plug_pid, :go)
      assert_receive {:blocking_chunk_started, ^plug_pid}, 1_000

      # 100_000 bytes less the 65_535 byte connection window leaves 34_465 bytes, which at 2KiB/s
      # takes ~17s: longer than the 15s bound, but at a rate well above the minimum
      send_until(
        socket,
        18_000,
        fn -> SimpleH2Client.send_window_update(socket, 0, 2_048) end,
        1_000
      )

      assert_receive {:blocking_chunk_returned, ^plug_pid}, 1_000
      refute_received {:blocking_chunk_error, ^plug_pid, _reason}
    end

    def slow_drain_test(conn) do
      send(__MODULE__, {:plug_ready, self()})
      receive do: (:go -> :ok)

      conn = send_chunked(conn, 200)
      send(__MODULE__, {:blocking_chunk_started, self()})
      blocking_chunk(conn, String.duplicate("a", 100_000))
    end

    def stream_window_blocking_test(conn) do
      send(__MODULE__, {:plug_ready, self()})
      receive do: (:go -> :ok)

      conn = send_chunked(conn, 200)
      send(__MODULE__, {:blocking_chunk_started, self()})
      blocking_chunk(conn, String.duplicate("a", 100))
    end

    defp blocking_chunk(conn, data) do
      case chunk(conn, data) do
        {:ok, conn} ->
          send(__MODULE__, {:blocking_chunk_returned, self()})
          conn

        {:error, reason} ->
          send(__MODULE__, {:blocking_chunk_error, self(), reason})
          conn
      end
    end

    defp send_until(socket, duration, fun, interval \\ 250) do
      _ = socket
      deadline = System.monotonic_time(:millisecond) + duration

      Stream.repeatedly(fn ->
        fun.()
        Process.sleep(interval)
        System.monotonic_time(:millisecond)
      end)
      |> Enum.find(&(&1 >= deadline))
    end

    defp ping_until(socket, duration) do
      deadline = System.monotonic_time(:millisecond) + duration

      Stream.repeatedly(fn ->
        SimpleH2Client.send_frame(socket, 6, 0, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>)
        Process.sleep(250)
        System.monotonic_time(:millisecond)
      end)
      |> Enum.find(&(&1 >= deadline))
    end
  end

  describe "HEADERS frames" do
    test "sends non-end of stream headers when there is a body", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", context.port)
      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert(SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"})
    end

    test "sends non-end of stream headers when there is a zero length body", context do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/no_body_response", context.port)
      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert(SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""})
    end

    def no_body_response(conn) do
      conn |> send_resp(200, <<>>)
    end

    test "breaks large headers into multiple CONTINUATION frames when sending", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/large_headers", context.port)

      random_string = for _ <- 1..60_000, into: "", do: <<Enum.random(~c"0123456789abcdef")>>
      <<to_send::binary-size(16_384), rest::binary>> = random_string
      SimpleH2Client.send_body(socket, 1, false, to_send)

      <<to_send::binary-size(16_384), rest::binary>> = rest
      SimpleH2Client.send_body(socket, 1, false, to_send)

      <<to_send::binary-size(16_384), rest::binary>> = rest
      SimpleH2Client.send_body(socket, 1, false, to_send)
      SimpleH2Client.send_body(socket, 1, true, rest)

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      # We assume that 60k of random data will get hpacked down into somewhere
      # between 49152 and 65536 bytes, so we'll need 3 packets total

      {:ok, :headers, 0, 1, fragment_1} = SimpleH2Client.recv_frame(socket)
      {:ok, :continuation, 0, 1, fragment_2} = SimpleH2Client.recv_frame(socket)
      {:ok, :continuation, 0, 1, fragment_3} = SimpleH2Client.recv_frame(socket)
      {:ok, :continuation, 4, 1, fragment_4} = SimpleH2Client.recv_frame(socket)

      {:ok, headers, _ctx} =
        [fragment_1, fragment_2, fragment_3, fragment_4]
        |> IO.iodata_to_binary()
        |> HPAX.decode(HPAX.new(4096))

      assert [
               {":status", "200"},
               {"date", _date},
               {"content-length", "2"},
               {"vary", "accept-encoding"},
               {"cache-control", "max-age=0, private, must-revalidate"},
               {"giant", ^random_string}
             ] = headers

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      assert SimpleH2Client.connection_alive?(socket)
    end

    def large_headers(conn) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> put_resp_header("giant", body)
      |> send_resp(200, "OK")
    end

    test "accepts well-formed headers without padding or priority", context do
      socket = SimpleH2Client.setup_connection(context)
      headers = headers_for_header_read_test(context)

      # Send unadorned headers
      SimpleH2Client.send_frame(socket, 1, 5, 1, headers)

      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    test "accepts well-formed headers with priority", context do
      socket = SimpleH2Client.setup_connection(context)
      headers = headers_for_header_read_test(context)

      # Send headers with priority
      SimpleH2Client.send_frame(socket, 1, 0x25, 1, [<<0, 0, 0, 3, 5>>, headers])

      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    test "accepts well-formed headers with padding", context do
      socket = SimpleH2Client.setup_connection(context)
      headers = headers_for_header_read_test(context)

      # Send headers with padding
      SimpleH2Client.send_frame(socket, 1, 0x0D, 1, [<<4>>, headers, <<1, 2, 3, 4>>])

      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    test "accepts well-formed headers with padding and priority", context do
      socket = SimpleH2Client.setup_connection(context)
      headers = headers_for_header_read_test(context)

      # Send headers with padding and priority
      SimpleH2Client.send_frame(socket, 1, 0x2D, 1, [
        <<4, 0, 0, 0, 0, 1>>,
        headers,
        <<1, 2, 3, 4>>
      ])

      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def headers_for_header_read_test(context) do
      headers = [
        {":method", "GET"},
        {":path", "/header_read_test"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"x-request-header", "Request"}
      ]

      ctx = HPAX.new(4096)
      {headers, _} = headers |> Enum.map(fn {k, v} -> {:store, k, v} end) |> HPAX.encode(ctx)
      IO.iodata_to_binary(headers)
    end

    def header_read_test(conn) do
      assert get_req_header(conn, "x-request-header") == ["Request"]

      conn |> send_resp(200, "OK")
    end

    test "accumulates header fragments over multiple CONTINUATION frames", context do
      socket = SimpleH2Client.setup_connection(context)

      <<header1::binary-size(20), header2::binary-size(20), header3::binary>> =
        headers_for_header_read_test(context)

      SimpleH2Client.send_frame(socket, 1, 1, 1, header1)
      SimpleH2Client.send_frame(socket, 9, 0, 1, header2)
      SimpleH2Client.send_frame(socket, 9, 4, 1, header3)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "2"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
      assert SimpleH2Client.connection_alive?(socket)
    end

    test "receives header fields in order", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/header_order_test"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"x-request-fruit", "banana"},
        {"x-request-fruit", "mango"}
      ]

      ctx = HPAX.new(4096)
      {headers, _} = headers |> Enum.map(fn {k, v} -> {:store, k, v} end) |> HPAX.encode(ctx)
      headers = IO.iodata_to_binary(headers)

      # Send headers with padding
      SimpleH2Client.send_frame(socket, 1, 0x0D, 1, [<<4>>, headers, <<1, 2, 3, 4>>])

      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def header_order_test(conn) do
      assert conn.req_headers == [{"x-request-fruit", "banana"}, {"x-request-fruit", "mango"}]
      assert get_req_header(conn, "x-request-fruit") == ["banana", "mango"]

      conn |> send_resp(200, "OK")
    end

    @tag :capture_log
    test "accepts HEADER frames sent as trailers", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")
      # An extension field named "trailers" is not one of RFC9113§8.2.2's
      # connection-specific fields and must not be rejected merely by name.
      SimpleH2Client.send_headers(socket, 1, true, [{"trailers", "extension-value"}], ctx)

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      assert SimpleH2Client.connection_alive?(socket)
    end

    test "logs how many trailers were ignored, not their content", context do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          socket = SimpleH2Client.setup_connection(context)

          {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
          SimpleH2Client.send_body(socket, 1, false, "OK")
          SimpleH2Client.send_headers(socket, 1, true, [{"x-loot", "trailer-value"}], ctx)

          {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
          {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

          assert SimpleH2Client.successful_response?(socket, 1, false)
          assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
        end)

      assert log =~ "Ignoring 1 trailer field(s)"
      refute log =~ "trailer-value"
    end

    @tag :capture_log
    test "accepts a trailer field encoded as an indexed entry with no value", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, _ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      # Static-table index 58 (`user-agent`) as an indexed field, which has no value; as a
      # trailer it must validate as an empty value
      SimpleH2Client.send_frame(socket, 1, 0x05, 1, <<0xBA>>)

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :capture_log
    test "rejects trailer HEADERS without END_STREAM", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, false, [{"x-trailer", "trailer"}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received trailers without END_STREAM"
    end

    @tag :capture_log
    test "validates connection-specific fields in trailers", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, true, [{"connection", "close"}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received connection-specific header"
    end

    @tag :capture_log
    test "validates every TE field line in trailers", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, true, [{"te", "trailers"}, {"te", "gzip"}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received invalid TE header"
    end

    @tag :capture_log
    test "validates field values in trailers", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, true, [{"x-trailer", "bad\rvalue"}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Field value contains invalid characters (RFC9113§8.2.1)"
    end

    @tag :capture_log
    test "validates regular field-name grammar in trailers", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, true, [{"bad/name", "value"}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :capture_log
    test "rejects edge whitespace in trailer field values", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, true, [{"x-trailer", "trailing "}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :capture_log
    test "rejects HEADER frames sent as trailers that contain pseudo headers", context do
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, false, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      SimpleH2Client.send_headers(socket, 1, true, [{":path", "/foo"}], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received trailers with pseudo headers"
    end

    @tag :capture_log
    test "closes with an error when receiving a zero stream ID", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 0, :get, "/echo", context.port)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) HEADERS frame with zero stream_id (RFC9113§6.2)"
    end

    @tag :capture_log
    test "closes with an error when receiving an even stream ID", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 2, :get, "/echo", context.port)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Received invalid stream identifier"
    end

    @tag :capture_log
    test "closes with an error when opening a stream with a lower ID than an earlier one",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 3, :get, "/body_response", context.port)
      assert SimpleH2Client.successful_response?(socket, 3, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, true, "OK"}

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", context.port)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 3, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) Received unexpected stream identifier (RFC9113§5.1.1)"
    end

    @tag :capture_log
    test "closes with an error on a header frame with undecompressable header block", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_frame(socket, 1, 0x2C, 1, <<2, 1::1, 12::31, 34, 1, 2, 3, 4, 5>>)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 9}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Header decode error"
    end

    @tag :capture_log
    test "returns a stream error if sent headers with uppercase names", context do
      socket = SimpleH2Client.setup_connection(context)

      # Take example from H2Spec
      headers =
        <<130, 135, 68, 137, 98, 114, 209, 65, 226, 240, 123, 40, 147, 65, 139, 8, 157, 92, 11,
          129, 112, 220, 109, 199, 26, 127, 64, 6, 88, 45, 84, 69, 83, 84, 2, 111, 107>>

      SimpleH2Client.send_frame(socket, 1, 5, 1, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received uppercase header"
    end

    @tag :capture_log
    test "returns a stream error for forbidden bytes in regular field names", context do
      for invalid_name <- [
            "",
            "bad name",
            "bad\tname",
            "bad:name",
            "bad/name",
            "bad(name",
            "bad" <> <<0x7F>>,
            "bad" <> <<0xFF>>
          ] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "GET"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"},
          {invalid_name, "value"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)
        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)
      end
    end

    @tag :capture_log
    test "returns a stream error if sent headers with invalid pseudo headers", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {":bogus", "bogus"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received invalid pseudo header"
    end

    @tag :capture_log
    test "returns a stream error if sent headers with response pseudo headers", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {":status", "200"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received invalid pseudo header"
    end

    @tag :capture_log
    test "returns a stream error if pseudo headers appear after regular ones", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {"regular-header", "boring"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Received pseudo headers after regular one"
    end

    @tag :capture_log
    test "returns an error if (almost) any hop-by-hop headers are present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"connection", "close"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received connection-specific header"
    end

    # RFC9113§8.2.2 names Proxy-Connection alongside Connection, Keep-Alive,
    # Transfer-Encoding and Upgrade.
    @tag :capture_log
    test "returns an error if the proxy-connection header is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"proxy-connection", "keep-alive"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received connection-specific header"
    end

    test "accepts TE header with a value of trailer", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/no_body_response"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"te", "trailers"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, true)
    end

    @tag :capture_log
    test "returns an error if TE header is present with a value other than trailers", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"te", "trailers, deflate"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received invalid TE header"
    end

    @tag :capture_log
    test "returns a stream error for invalid :authority syntax", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "user@example.com"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received invalid :authority"
    end

    @tag :capture_log
    test "returns a stream error if :method pseudo header is missing", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected 1 :method headers"
    end

    @tag :capture_log
    test "returns a stream error if multiple :method pseudo headers are received", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected 1 :method headers"
    end

    @tag :capture_log
    test "returns a stream error if :scheme pseudo header is missing", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected 1 :scheme headers"
    end

    @tag :capture_log
    test "returns a stream error if multiple :scheme pseudo headers are received", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected 1 :scheme headers"
    end

    @tag :capture_log
    test "returns a stream error if :path pseudo header is missing", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received empty :path"
    end

    @tag :capture_log
    test "returns a stream error if multiple :path pseudo headers are received", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected 1 :path headers"
    end

    @tag :capture_log
    test "returns a stream error if :path pseudo headers is empty", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", ""},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Path does not start with /"
    end

    @tag :capture_log
    test "returns a stream error if multiple :authority pseudo headers are received", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "HEAD"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected at most 1 :authority headers"
    end

    test "accepts a host header matching :authority", context do
      for {authority, host} <- [
            {"a.example", "a.example"},
            {"A.Example", "a.EXAMPLE"},
            {"a.example:443", "A.EXAMPLE:00443"}
          ] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "HEAD"},
          {":path", "/no_body_response"},
          {":scheme", "https"},
          {":authority", authority},
          {"host", host}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.successful_response?(socket, 1, true)
      end
    end

    @tag :capture_log
    test "returns a stream error if host and :authority disagree", context do
      for {authority, host} <- [
            {"a.example", "b.example"},
            {"a.example:443", "a.example:444"},
            {"a.example", "a.example:443"},
            {"a.example:443", "a.example"}
          ] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "HEAD"},
          {":path", "/no_body_response"},
          {":scheme", "https"},
          {":authority", authority},
          {"host", host}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)

        assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

        assert msg ==
                 "** (Bandit.HTTP2.Errors.StreamError) Host header differs from :authority (RFC9113§8.3.1)"
      end
    end

    @tag :capture_log
    test "returns a stream error if multiple host headers are received", context do
      for authority <- [[], [{":authority", "a.example"}]],
          second_host <- ["a.example", "b.example"] do
        socket = SimpleH2Client.setup_connection(context)

        headers =
          [
            {":method", "HEAD"},
            {":path", "/no_body_response"},
            {":scheme", "https"}
          ] ++ authority ++ [{"host", "a.example"}, {"host", second_host}]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)

        assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
        assert msg == "** (Bandit.HTTP2.Errors.StreamError) Expected at most 1 host headers"
      end
    end

    @tag :capture_log
    test "returns a stream error for invalid host syntax when :authority is present", context do
      for host <- ["user@a.example", "a.example:invalid", "a.example:65536", "[::1"] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "HEAD"},
          {":path", "/no_body_response"},
          {":scheme", "https"},
          {":authority", "a.example"},
          {"host", host}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)

        assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
        assert msg == "** (Bandit.HTTP2.Errors.StreamError) Received invalid host header"
      end
    end

    @tag :capture_log
    test "returns a stream error if a header value contains a bare CR (RFC9113§8.2.1)", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"x-foo", "a\rb"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Field value contains invalid characters (RFC9113§8.2.1)"
    end

    @tag :capture_log
    test "returns a stream error if a header value contains a bare LF (RFC9113§8.2.1)", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"x-foo", "a\nx-injected: yes"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Field value contains invalid characters (RFC9113§8.2.1)"
    end

    @tag :capture_log
    test "returns a stream error if a header value contains a NUL byte (RFC9113§8.2.1)",
         context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"x-foo", "a\0b"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Field value contains invalid characters (RFC9113§8.2.1)"
    end

    @tag :capture_log
    test "returns a stream error if a field value begins or ends with SP or HTAB", context do
      for invalid_value <- [" leading", "trailing ", "\tleading", "trailing\t"] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "GET"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"},
          {"x-test", invalid_value}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)
        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)
      end
    end

    @tag :capture_log
    test "returns a stream error for control bytes and DEL in regular field values", context do
      for invalid_byte <- [0x01, 0x0B, 0x0C, 0x1F, 0x7F] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "GET"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"},
          {"x-test", "before" <> <<invalid_byte>> <> "after"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)
        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)
      end
    end

    @tag :capture_log
    test "returns a stream error for control bytes in pseudo-field values", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/before" <> <<0x01>> <> "after"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :capture_log
    test "applies field-value validation to pseudo-header fields", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/\t"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :capture_log
    test "validates :authority before parsing it", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port} "}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
      assert SimpleH2Client.connection_alive?(socket)
    end

    test "accepts an indexed static-table field with no value as an empty value", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {:store, ":method", "GET"},
        {:store, ":path", "/echo_user_agent"},
        {:store, ":scheme", "https"},
        {:store, ":authority", "localhost:#{context.port}"}
      ]

      {block, _} = HPAX.encode(headers, HPAX.new(4096))

      # Append static-table index 58 (`user-agent`) as an indexed field, which has no value
      fragment = IO.iodata_to_binary(block) <> <<0xBA>>
      SimpleH2Client.send_frame(socket, 1, 0x05, 1, fragment)

      assert {:ok, 1, false, [{":status", "200"} | _], _ctx} =
               SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ~s([""])}
    end

    test "combines Cookie headers per RFC9113§8.2.3", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/cookie_check"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"},
        {"cookie", "a=b"},
        {"cookie", "c=d"},
        {"cookie", "e=f"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def cookie_check(conn) do
      assert get_req_header(conn, "cookie") == ["a=b; c=d; e=f"]

      conn |> send_resp(200, "OK")
    end

    def echo_user_agent(conn) do
      conn |> send_resp(200, inspect(get_req_header(conn, "user-agent")))
    end

    test "breaks Cookie headers up per RFC9113§8.2.3", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/cookie_write_check"},
        {":scheme", "https"},
        {":authority", "localhost:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "2"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"cookie", "a=b"},
                {"cookie", "c=d"},
                {"cookie", "e=f"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def cookie_write_check(conn) do
      conn |> put_resp_header("cookie", "a=b; c=d; e=f") |> send_resp(200, "OK")
    end

    test "omits connection-specific response headers per RFC9113§8.2.2", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(
        socket,
        1,
        :get,
        "/connection_specific_headers",
        context.port
      )

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"content-length", "2"},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"x-before", "kept"},
                {"x-after", "kept"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    def connection_specific_headers(conn) do
      conn
      |> put_resp_header("x-before", "kept")
      |> put_resp_header("connection", "close")
      |> put_resp_header("keep-alive", "timeout=5, max=100")
      |> put_resp_header("proxy-connection", "keep-alive")
      |> put_resp_header("transfer-encoding", "chunked")
      |> put_resp_header("upgrade", "h2c")
      |> put_resp_header("x-after", "kept")
      |> send_resp(200, "OK")
    end

    test "omits connection-specific response headers on chunked responses per RFC9113§8.2.2",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(
        socket,
        1,
        :get,
        "/chunked_connection_specific_headers",
        context.port
      )

      assert {:ok, 1, false,
              [
                {":status", "200"},
                {"date", _date},
                {"vary", "accept-encoding"},
                {"cache-control", "max-age=0, private, must-revalidate"},
                {"x-after", "kept"}
              ], _ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "OK"}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, ""}
    end

    def chunked_connection_specific_headers(conn) do
      conn
      |> put_resp_header("connection", "keep-alive")
      |> put_resp_header("transfer-encoding", "chunked")
      |> put_resp_header("x-after", "kept")
      |> send_chunked(200)
      |> chunk("OK")
      |> elem(1)
    end

    test "handles changes to client's header table size", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", context.port)

      {:ok, 1, false,
       [
         {":status", "200"},
         {"date", _date},
         {"content-length", "2"},
         {"vary", "accept-encoding"},
         {"cache-control", "max-age=0, private, must-revalidate"}
       ], ctx} = SimpleH2Client.recv_headers(socket)

      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      # Shrink our decoding table size
      SimpleH2Client.exchange_client_settings(socket, <<1::16, 1::32>>)

      ctx = HPAX.resize(ctx, 1)

      SimpleH2Client.send_simple_headers(socket, 3, :get, "/body_response", context.port)

      {:ok, 3, false,
       [
         {":status", "200"},
         {"date", _date},
         {"content-length", "2"},
         {"vary", "accept-encoding"},
         {"cache-control", "max-age=0, private, must-revalidate"}
       ], _ctx} = SimpleH2Client.recv_headers(socket, ctx)

      assert SimpleH2Client.recv_body(socket) == {:ok, 3, true, "OK"}
    end

    test "does not index response headers whose values rarely repeat (RFC7541§6.2.2)", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/volatile_headers", context.port)
      assert {:ok, 1, false, headers, ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      volatile_headers = [
        {"age", "12"},
        {"content-length", "2"},
        {"etag", ~s("33a64df5")},
        {"location", "/elsewhere"},
        {"set-cookie", "session=abc123; path=/"}
      ]

      # They all reach the client intact, but none of them were added to its HPACK table
      for {name, value} <- volatile_headers do
        assert {name, value} in headers
        refute in_hpack_table?(ctx, name, value)
      end

      # Headers whose values do repeat are still indexed
      assert in_hpack_table?(ctx, "cache-control", "max-age=0, private, must-revalidate")
      assert in_hpack_table?(ctx, "x-frame-options", "DENY")
    end

    def volatile_headers(conn) do
      conn
      |> put_resp_header("age", "12")
      |> put_resp_header("etag", ~s("33a64df5"))
      |> put_resp_header("location", "/elsewhere")
      |> put_resp_header("set-cookie", "session=abc123; path=/")
      |> put_resp_header("x-frame-options", "DENY")
      |> send_resp(200, "OK")
    end

    test "indexes the name of x-request-id but not each of its values", context do
      socket = SimpleH2Client.setup_connection(context)

      # The first response adds the header to the table, which is how its name gets indexed
      SimpleH2Client.send_simple_headers(socket, 1, :get, "/request_id/first", context.port)
      assert {:ok, 1, false, headers, ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
      assert {"x-request-id", "first"} in headers

      # Later responses refer to that name instead of spelling it out, and add nothing more
      ctx =
        for {stream_id, id} <- [{3, "second"}, {5, "third"}], reduce: ctx do
          ctx ->
            path = "/request_id/#{id}"
            SimpleH2Client.send_simple_headers(socket, stream_id, :get, path, context.port)
            assert {:ok, :headers, _flags, ^stream_id, block} = SimpleH2Client.recv_frame(socket)
            assert SimpleH2Client.recv_body(socket) == {:ok, stream_id, true, "OK"}

            assert :binary.match(block, "x-request-id") == :nomatch
            assert {:ok, headers, ctx} = HPAX.decode(block, ctx)
            assert {"x-request-id", id} in headers
            ctx
        end

      assert in_hpack_table?(ctx, "x-request-id", "first")
      refute in_hpack_table?(ctx, "x-request-id", "second")
      refute in_hpack_table?(ctx, "x-request-id", "third")
    end

    def request_id(conn) do
      conn
      |> put_resp_header("x-request-id", List.last(conn.path_info))
      |> send_resp(200, "OK")
    end

    # Whether the given header is in the HPACK table that `ctx` holds. A header which is in the
    # table encodes as a single index byte (RFC7541§6.1); one which is not needs a literal
    defp in_hpack_table?(ctx, name, value) do
      {block, _ctx} = HPAX.encode([{:no_store, name, value}], ctx)
      IO.iodata_length(block) == 1
    end

    @tag :capture_log
    test "returns a stream error if sent header block is too large", context do
      context = https_server(context, http_2_options: [max_header_block_size: 40])
      socket = SimpleH2Client.setup_connection(context)

      headers =
        [
          {":method", "HEAD"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "localhost:#{context[:port]}"}
        ] ++ for i <- 1..37, do: {"header#{i}", "foo"}

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Received overlong headers"
    end

    test "returns a stream error (without closing the connection) if the decoded header list exceeds max_header_list_size",
         context do
      context =
        https_server(context,
          http_2_options: [default_local_settings: [max_header_list_size: 1000]]
        )

      socket = SimpleH2Client.setup_connection(context)

      headers =
        [
          {":method", "GET"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "localhost:#{context[:port]}"}
        ] ++ for i <- 1..50, do: {"x-header-#{i}", String.duplicate("a", 50)}

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 11}

      # The connection (and its HPACK decoder state) remains usable for subsequent streams
      {:ok, _ctx} =
        SimpleH2Client.send_simple_headers(socket, 3, :get, "/body_response", context[:port])

      assert {:ok, 3, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
    end

    @tag :capture_log
    test "rejects an oversized decoded header list on an even stream as a connection error",
         context do
      context =
        https_server(context,
          http_2_options: [default_local_settings: [max_header_list_size: 1000]]
        )

      socket = SimpleH2Client.setup_connection(context)
      headers = for i <- 1..50, do: {"x-header-#{i}", String.duplicate("a", 50)}
      SimpleH2Client.send_headers(socket, 2, true, headers)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Received invalid stream identifier"
    end

    test "a stream refused for an oversized decoded header list cannot be opened again",
         context do
      context =
        https_server(context,
          http_2_options: [default_local_settings: [max_header_list_size: 1000]]
        )

      socket = SimpleH2Client.setup_connection(context)
      headers = for i <- 1..50, do: {"x-header-#{i}", String.duplicate("a", 50)}
      SimpleH2Client.send_headers(socket, 3, true, headers)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 3, 11}

      SimpleH2Client.send_simple_headers(socket, 3, :get, "/body_response", context[:port])
      SimpleH2Client.send_simple_headers(socket, 5, :get, "/body_response", context[:port])

      assert {:ok, 5, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 5, true, "OK"}
      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag :capture_log
    test "an oversized decoded trailer list resets the stream process without a response",
         context do
      context =
        https_server(context,
          thousand_island_options: [read_timeout: 2_000],
          http_2_options: [default_local_settings: [max_header_list_size: 1000]]
        )

      socket = SimpleH2Client.setup_connection(context)
      {:ok, ctx} = SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context[:port])

      assert_receive {:telemetry, [:bandit, :request, :start], _, _}, 1_000

      trailers = for i <- 1..50, do: {"x-trailer-#{i}", String.duplicate("a", 50)}
      SimpleH2Client.send_headers(socket, 1, true, trailers, ctx)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 11}

      assert_receive {:telemetry, [:bandit, :request, :stop], _, %{error: error}}, 1_000
      assert error == "Received RST_STREAM from client: enhance_your_calm (11)"
      assert SimpleH2Client.connection_alive?(socket)
    end

    test "does not enforce a limit on decoded header list size when max_header_list_size is overridden to :infinity",
         context do
      context =
        https_server(context,
          http_2_options: [default_local_settings: [max_header_list_size: :infinity]]
        )

      socket = SimpleH2Client.setup_connection(context)

      # A single dynamic-table entry sized to just fit Bandit's default 4096 byte HPACK table,
      # referenced many times, decodes to a many-megabyte header list. This must NOT be
      # rejected, since max_header_list_size: :infinity means no limit is enforced
      big_value = String.duplicate("a", 4063)

      headers =
        [
          {":method", "GET"},
          {":path", "/body_response"},
          {":scheme", "https"},
          {":authority", "localhost:#{context[:port]}"}
        ] ++ for _ <- 1..3000, do: {"x", big_value}

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert {:ok, 1, false, _headers, _ctx} = SimpleH2Client.recv_headers(socket)
    end
  end

  describe "PRIORITY frames" do
    test "receives PRIORITY frames without complaint (and does nothing)", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_priority(socket, 1, 3, 4)

      assert SimpleH2Client.connection_alive?(socket)
    end
  end

  describe "RST_STREAM frames" do
    test "sends RST_FRAME with no error if stream task ends with an unclosed client", context do
      socket = SimpleH2Client.setup_connection(context)

      # Send headers with end_stream bit cleared
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/body_response", context.port)
      SimpleH2Client.recv_headers(socket)
      SimpleH2Client.recv_body(socket)

      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 0}
      assert SimpleH2Client.connection_alive?(socket)
    end

    @tag read_timeout: 100
    test "does not send an RST_FRAME if stream task ends with a closed client", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/body_response", context.port)
      SimpleH2Client.recv_headers(socket)
      SimpleH2Client.recv_body(socket)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
    end

    @tag :capture_log
    test "sends RST_FRAME with internal error if we don't set a response with a closed client",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/no_response_get", context.port)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 2}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.StreamError) Terminating stream in remote_closed state"
    end

    def no_response_get(conn) do
      # Ensure we pick up any end_streams that were sent
      {:ok, _, conn} = read_body(conn)
      # We need to manually muck with the Conn to act as if we've already sent a response since we
      # otherwise send an empty response if the user's plug does not
      %{conn | state: :sent}
    end

    @tag :capture_log
    test "sends RST_FRAME with internal error if we don't set a response with an open client",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/no_response_post", context.port)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 2}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Terminating stream in open state"
    end

    def no_response_post(conn) do
      # We need to manually muck with the Conn to act as if we've already sent a response since we
      # otherwise send an empty response if the user's plug does not
      %{conn | state: :sent}
    end

    @tag :capture_log
    test "rejects RST_STREAM frames received on an idle stream", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_rst_stream(socket, 1, 0)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.ConnectionError) Received RST_STREAM in idle state"
    end

    @tag :capture_log
    test "raises an error upon receipt of an RST_STREAM frame during reading", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_rst_stream(socket, 1, 99)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Received RST_STREAM from client: unknown (99)"
    end

    @tag :capture_log
    test "raises an error upon receipt of an RST_STREAM frame during writing", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/write_after_delay", context.port)
      SimpleH2Client.send_rst_stream(socket, 1, 99)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Received RST_STREAM from client: unknown (99)"
    end

    def write_after_delay(conn) do
      Process.sleep(10)
      send_resp(conn, 200, "OK")
    end

    test "considers :no_error RST_STREAM frame as a normal closure during chunk writing",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/expect_chunk_error", context.port)
      SimpleH2Client.send_rst_stream(socket, 1, 0)

      refute_receive {:log, %{level: :error}}
    end

    test "considers :cancel RST_STREAM frame as a normal closure during chunk writing",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/expect_chunk_error", context.port)
      SimpleH2Client.send_rst_stream(socket, 1, 8)

      refute_receive {:log, %{level: :error}}
    end

    def expect_chunk_error(conn) do
      conn = send_chunked(conn, 200)
      Process.sleep(100)
      {:error, :closed} = chunk(conn, "CHUNK")
      conn
    end

    @tag :capture_log
    test "rejects connections that exceed RST_STREAM rate limit", context do
      context = https_server(context, http_2_options: [max_reset_stream_rate: {3, 1000}])
      socket = SimpleH2Client.setup_connection(context)
      port = context[:port]

      # Create streams first by sending headers, then send RST_STREAM frames
      for stream_id <- [1, 3, 5, 7] do
        SimpleH2Client.send_simple_headers(socket, stream_id, :get, "/echo", port)
        SimpleH2Client.send_rst_stream(socket, stream_id, 8)
      end

      # Connection should be closed due to rate limiting. We expect to see the connection closed
      # but the server may send RST_STREAM frames before GOAWAY, so just check that connection is closed
      refute SimpleH2Client.connection_alive?(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg =~ "Stream resets rate exceeded"
    end

    @tag read_timeout: 100
    @tag :capture_log
    test "allows RST_STREAM frames within rate limit", context do
      context = https_server(context, http_2_options: [max_reset_stream_rate: {5, 1000}])
      socket = SimpleH2Client.setup_connection(context)
      port = context[:port]

      # Create streams first by sending headers, then send RST_STREAM frames (within limit)
      for stream_id <- [1, 3, 5] do
        SimpleH2Client.send_simple_headers(socket, stream_id, :get, "/slow_body_response", port)
        SimpleH2Client.send_rst_stream(socket, stream_id, 8)
      end

      # Should be able to make a normal request
      SimpleH2Client.send_simple_headers(socket, 7, :get, "/slow_body_response", port)

      t1 = for _ <- 1..3, do: SimpleH2Client.recv_frame(socket)

      # Streams 1/3/5 are reset by the client before the slow handler responds. Per RFC9113§6.4 the
      # server must not send any frame on a stream after receiving RST_STREAM, so those streams emit
      # nothing. Only stream 7 (never reset) responds; the GOAWAY is the read-timeout connection close.
      assert t1
             ~> in_any_order([
               {:ok, :headers, integer(), 7, string()},
               {:ok, :data, integer(), 7, "OK"},
               {:ok, :goaway, 0, 0, <<7::32, 0::32>>}
             ])
    end

    test "disables rate limiting when max_reset_stream_rate is nil", context do
      context = https_server(context, http_2_options: [max_reset_stream_rate: nil])
      socket = SimpleH2Client.setup_connection(context)
      port = context[:port]

      # Create streams first by sending headers, then send many RST_STREAM frames
      for stream_id <- 1..20//2 do
        SimpleH2Client.send_simple_headers(socket, stream_id, :get, "/slow_body_response", port)
        SimpleH2Client.send_rst_stream(socket, stream_id, 8)
      end

      # Connection should remain alive
      assert SimpleH2Client.connection_alive?(socket)
    end
  end

  describe "SETTINGS frames" do
    test "the server should acknowledge a client's SETTINGS frames", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      SimpleH2Client.send_frame(socket, 4, 0, 0, <<>>)
      assert {:ok, :settings, 1, 0, <<>>} == SimpleH2Client.recv_frame(socket)
    end
  end

  describe "PUSH_PROMISE frames" do
    @tag :capture_log
    test "the server should reject any received PUSH_PROMISE frames", context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      SimpleH2Client.send_frame(socket, 5, 0, 1, <<0, 0, 0, 3, 1, 2, 3>>)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) PUSH_PROMISE frame received (RFC9113§8.4)"
    end
  end

  describe "PING frames" do
    test "the server should acknowledge a client's PING frames", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_frame(socket, 6, 0, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>)
      assert {:ok, :ping, 1, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>} == SimpleH2Client.recv_frame(socket)
    end
  end

  describe "GOAWAY frames" do
    test "the server should send a GOAWAY frame when shutting down", context do
      socket = SimpleH2Client.setup_connection(context)

      assert SimpleH2Client.connection_alive?(socket)

      ThousandIsland.stop(context.server_pid)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 0}
    end

    @tag read_timeout: 100
    test "the server should close the connection upon receipt of a GOAWAY frame", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_goaway(socket, 0, 0)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 0}
    end

    @tag read_timeout: 100
    test "the server should return the last received stream id in the GOAWAY frame", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 99, :get, "/echo", context.port)
      SimpleH2Client.successful_response?(socket, 99, false)
      SimpleH2Client.recv_body(socket)
      SimpleH2Client.send_goaway(socket, 0, 0)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 99, 0}
    end
  end

  describe "graceful shutdown (RFC9113§6.8)" do
    setup do
      Process.register(self(), __MODULE__)
      :ok
    end

    def shutdown_test(conn) do
      send(__MODULE__, {:plug_ready, self()})
      receive do: (:go -> :ok)
      send_resp(conn, 200, "OK")
    end

    test "finishes in-flight streams and refuses new ones while shutting down", context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      {:ok, ctx} =
        SimpleH2Client.send_simple_headers(socket, 1, :get, "/shutdown_test", context[:port])

      assert_receive {:plug_ready, plug_pid}, 1_000

      stop_task = Task.async(fn -> ThousandIsland.stop(context[:server_pid]) end)

      # The shutdown is announced with a GOAWAY naming the largest possible stream, so the client
      # knows that any stream it has already opened may yet complete
      assert {:ok, :goaway, 0, 0, <<2_147_483_647::32, 0::32>>} =
               SimpleH2Client.recv_frame(socket)

      # A stream opened after that is refused, which the client may safely retry elsewhere
      SimpleH2Client.send_simple_headers(socket, 3, :get, "/shutdown_test", context[:port], ctx)

      assert SimpleH2Client.recv_rst_stream(socket) ==
               {:ok, 3, Bandit.HTTP2.Errors.refused_stream()}

      # The stream that was in flight is served to completion
      send(plug_pid, :go)
      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      # Only then does the connection close, with a GOAWAY naming the last stream it processed
      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
      assert Task.await(stop_task) == :ok
    end

    test "keeps servicing the connection while shutting down", context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :get, "/shutdown_test", context[:port])
      assert_receive {:plug_ready, plug_pid}, 1_000

      stop_task = Task.async(fn -> ThousandIsland.stop(context[:server_pid]) end)

      assert {:ok, :goaway, 0, 0, <<2_147_483_647::32, 0::32>>} =
               SimpleH2Client.recv_frame(socket)

      # Connection-level frames from the client are still answered during the drain
      SimpleH2Client.send_frame(socket, 6, 0, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>)
      assert SimpleH2Client.recv_frame(socket) == {:ok, :ping, 1, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>}

      send(plug_pid, :go)
      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 1, 0}
      assert Task.await(stop_task) == :ok
    end
  end

  describe "WINDOW_UPDATE frames (upload direction)" do
    test "tops the connection receive window up to its target on first uploaded DATA frame",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, true, "OK")

      expected_adjustment = 16_777_216 - 65_535 + 2

      {:ok, 0, ^expected_adjustment} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}
    end

    test "manages connection and stream receive windows separately", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, true, "OK")

      expected_adjustment = 16_777_216 - 65_535 + 2

      {:ok, 0, ^expected_adjustment} = SimpleH2Client.recv_window_update(socket)

      assert {:ok, 1, false, [{":status", "200"} | _], ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      SimpleH2Client.send_simple_headers(socket, 3, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 3, false, "OK")
      SimpleH2Client.send_body(socket, 3, true, "")

      # We should only see a stream update here, which tops the stream window up to its target
      expected_adjustment = 1_048_576 - 65_535 + 2
      {:ok, 3, ^expected_adjustment} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 3, false, ctx)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, true, "OK"}
    end

    test "seeds the stream receive window from a configured initial_window_size", context do
      context =
        context
        |> https_server(http_2_options: [default_local_settings: [initial_window_size: 100_000]])
        |> Enum.into(context)

      socket = SimpleH2Client.setup_connection(context)

      # Warm up and drain the connection-level window update (which is unaffected by
      # initial_window_size) by fully closing out a first stream
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, true, "OK")

      {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)

      assert {:ok, 1, false, [{":status", "200"} | _], ctx} = SimpleH2Client.recv_headers(socket)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "OK"}

      # With the connection window already refreshed well above its update threshold, send
      # a second stream's body as a non-final DATA frame (so its own window update, which is
      # skipped when a DATA frame ends the stream, is actually emitted) followed by an empty
      # end_stream frame. This isolates a stream-level update. With the fix, it is seeded from
      # the advertised initial_window_size (100_000) rather than the hardcoded default of
      # 65_535, so the client's send window (which started at the advertised value) lands at
      # exactly the stream's target rather than being pushed past it.
      SimpleH2Client.send_simple_headers(socket, 3, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 3, false, "OK")
      SimpleH2Client.send_body(socket, 3, true, "")

      expected_adjustment = 1_048_576 - 100_000 + 2
      {:ok, 3, ^expected_adjustment} = SimpleH2Client.recv_window_update(socket)

      assert SimpleH2Client.successful_response?(socket, 3, false, ctx)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, true, "OK"}
    end

    test "does not issue a subsequent connection update until receive window falls to half its target",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/large_post", context.port)

      window = 65_535
      Process.put(:stream_credit, 65_535)

      # Send a single byte to get the window moved up and ensure we see a window update
      upload(socket, false, "a")
      window = window - 1

      {:ok, 0, adjustment} = recv_connection_window_update(socket)

      window = window + adjustment
      assert window == 16_777_216

      # Send 511 chunks of 2^14 bytes to end up just shy of expecting a window update (we expect
      # one when our window falls to 2^23)
      iters = 511
      # Our duplicated string is 2^3 bytes long, so dupe is 2^11 times to get 2^14 bytes
      chunk = String.duplicate("01234567", 1 <<< 11)

      for _n <- 1..iters do
        upload(socket, false, chunk)
      end

      # Adjust our window down for the frames we just sent
      window = window - iters * IO.iodata_length(chunk)

      assert window > 1 <<< 23

      # Ensure we have not received a connection window update by pinging
      Transport.send(socket, <<0, 0, 8, 6, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8>>)
      assert recv_connection_window_update(socket) == :ping_ack

      # Now send one more chunk and update our window size
      upload(socket, true, chunk)
      window = window - IO.iodata_length(chunk)

      # We should now be at or below 2^23 and so we expect an update
      assert window <= 1 <<< 23
      {:ok, 0, adjustment} = recv_connection_window_update(socket)
      window = window + adjustment
      assert window == 16_777_216

      assert {:ok, 1, true, body} = recv_body_skipping_window_updates(socket)
      assert body == "#{1 + (iters + 1) * IO.iodata_length(chunk)}"
    end

    # Sends a DATA frame on stream 1, first waiting for stream window if the server has not yet
    # granted enough of it. The stream window is replenished by the server as the stream consumes
    # data; we track it in the process dictionary as stream-level WINDOW_UPDATEs go by
    defp upload(socket, end_stream, data) do
      size = byte_size(data)

      if Process.get(:stream_credit) < size do
        case SimpleH2Client.recv_frame(socket) do
          {:ok, :window_update, _flags, 1, <<0::1, update::31>>} ->
            Process.put(:stream_credit, Process.get(:stream_credit) + update)
            upload(socket, end_stream, data)

          other ->
            flunk("Unexpected frame while waiting for stream window: #{inspect(other)}")
        end
      else
        Process.put(:stream_credit, Process.get(:stream_credit) - size)
        SimpleH2Client.send_body(socket, 1, end_stream, data)
      end
    end

    # Returns the next connection-level WINDOW_UPDATE, or :ping_ack if a PING ack arrives first.
    # Stream-level WINDOW_UPDATEs (which are tallied) and response frames are skipped
    defp recv_connection_window_update(socket) do
      case SimpleH2Client.recv_frame(socket) do
        {:ok, :window_update, _flags, 0, <<0::1, update::31>>} ->
          {:ok, 0, update}

        {:ok, :window_update, _flags, 1, <<0::1, update::31>>} ->
          Process.put(:stream_credit, Process.get(:stream_credit) + update)
          recv_connection_window_update(socket)

        {:ok, :ping, _flags, 0, _body} ->
          :ping_ack

        {:ok, _type, _flags, _stream_id, _body} ->
          recv_connection_window_update(socket)
      end
    end

    defp recv_body_skipping_window_updates(socket) do
      case SimpleH2Client.recv_frame(socket) do
        {:ok, :data, flags, stream_id, body} -> {:ok, stream_id, (flags &&& 0x01) == 0x01, body}
        {:ok, _type, _flags, _stream_id, _body} -> recv_body_skipping_window_updates(socket)
      end
    end

    def large_post(conn) do
      do_large_post(conn, 0)
    end

    defp do_large_post(conn, size) do
      case read_body(conn) do
        {:ok, body, conn} -> conn |> send_resp(200, "#{size + IO.iodata_length(body)}")
        {:more, body, conn} -> do_large_post(conn, size + IO.iodata_length(body))
      end
    end
  end

  describe "WINDOW_UPDATE frames (download direction)" do
    test "respects the remaining space in the connection's send window", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)

      # Give ourselves lots of room on the stream
      SimpleH2Client.send_window_update(socket, 1, 1_000_000)

      SimpleH2Client.send_body(socket, 1, false, String.duplicate("a", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("b", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("c", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("d", 16_383))

      assert {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      assert {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      # We must wait for the server to return stream window before sending the rest
      SimpleH2Client.send_body(socket, 1, true, "d" <> String.duplicate("e", 100))
      assert SimpleH2Client.successful_response?(socket, 1, false)

      # Expect 65_535 bytes as that is our initial connection window
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("b", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("c", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("d", 16_383)}

      # Grow the connection window by 100 and observe that we get 100 more bytes
      SimpleH2Client.send_window_update(socket, 0, 100)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "d" <> String.duplicate("e", 99)}

      # Grow the connection window by another 100 and observe that we get the rest of the response
      # Also note that we receive end_of_stream here
      SimpleH2Client.send_window_update(socket, 0, 100)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "e"}
    end

    test "respects the remaining space in the stream's send window", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)

      # Give ourselves lots of room on the connection
      SimpleH2Client.send_window_update(socket, 0, 1_000_000)

      SimpleH2Client.send_body(socket, 1, false, String.duplicate("a", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("b", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("c", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("d", 16_383))

      assert {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      assert {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      # We must wait for the server to return stream window before sending the rest
      SimpleH2Client.send_body(socket, 1, true, "d" <> String.duplicate("e", 100))
      assert SimpleH2Client.successful_response?(socket, 1, false)

      # Expect 65_535 bytes as that is our initial stream window
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("b", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("c", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("d", 16_383)}

      # Grow the stream window by 100 and observe that we get 100 more bytes
      SimpleH2Client.send_window_update(socket, 1, 100)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, "d" <> String.duplicate("e", 99)}

      # Grow the stream window by another 100 and observe that we get the rest of the response
      # Also note that we receive end_of_stream here
      SimpleH2Client.send_window_update(socket, 1, 100)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "e"}
    end

    test "promptly unblocks a stream blocked on the stream send window when the client resets it",
         context do
      socket = SimpleH2Client.setup_connection(context)

      # Give ourselves lots of room on the connection
      SimpleH2Client.send_window_update(socket, 0, 1_000_000)

      # Set our initial stream window size to something small
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 100::32>>)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)
      SimpleH2Client.send_body(socket, 1, true, String.duplicate("a", 16_384))

      assert {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      assert SimpleH2Client.successful_response?(socket, 1, false)

      # Expect 100 bytes as that is our initial stream window; the stream is now
      # blocked waiting for stream window space
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 100)}

      # Reset the stream and expect the blocked stream to unwind promptly (well before
      # its read_timeout) without sending an RST_STREAM of its own (RFC9113§6.4)
      SimpleH2Client.send_rst_stream(socket, 1, 8)

      assert_receive {:telemetry, [:bandit, :request, :stop], _, %{error: _}}, 1_000
      assert SimpleH2Client.connection_alive?(socket)
    end

    test "respects both stream and connection windows in complex scenarios", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)

      SimpleH2Client.send_body(socket, 1, false, String.duplicate("a", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("b", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("c", 16_384))
      SimpleH2Client.send_body(socket, 1, false, String.duplicate("d", 16_384))
      SimpleH2Client.send_body(socket, 1, true, String.duplicate("e", 99))

      assert {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      assert {:ok, 1, _} = SimpleH2Client.recv_window_update(socket)

      assert {:ok, 1, false, [{":status", "200"} | _], ctx} = SimpleH2Client.recv_headers(socket)

      # Expect 65_535 bytes as that is our initial connection window
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("b", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("c", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("d", 16_383)}

      # Start a second stream and observe that it gets blocked right away
      SimpleH2Client.send_simple_headers(socket, 3, :post, "/echo", context.port)

      SimpleH2Client.send_body(socket, 3, false, String.duplicate("A", 16_384))
      SimpleH2Client.send_body(socket, 3, false, String.duplicate("B", 16_384))
      SimpleH2Client.send_body(socket, 3, false, String.duplicate("C", 16_384))
      SimpleH2Client.send_body(socket, 3, false, String.duplicate("D", 16_384))
      SimpleH2Client.send_body(socket, 3, true, String.duplicate("E", 99))

      assert {:ok, 3, _} = SimpleH2Client.recv_window_update(socket)
      assert SimpleH2Client.successful_response?(socket, 3, false, ctx)

      # Grow the connection window by 65_535 and observe that we get bytes on 3
      # since 1 is blocked on its stream window
      SimpleH2Client.send_window_update(socket, 0, 65_535)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, false, String.duplicate("A", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, false, String.duplicate("B", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, false, String.duplicate("C", 16_384)}
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, false, String.duplicate("D", 16_383)}

      # Grow the stream windows such that we expect to see 100 bytes from 1 and 50 bytes from
      # 3. Also note that we receive end_of_stream on stream 1 here
      SimpleH2Client.send_window_update(socket, 1, 100)
      SimpleH2Client.send_window_update(socket, 0, 150)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "d" <> String.duplicate("e", 99)}

      SimpleH2Client.send_window_update(socket, 3, 100)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, false, "D" <> String.duplicate("E", 49)}

      # Finally grow our connection window and verify we get the last of stream 3
      SimpleH2Client.send_window_update(socket, 0, 50)
      assert SimpleH2Client.recv_body(socket) == {:ok, 3, true, String.duplicate("E", 50)}
    end

    test "updates new stream send windows based on SETTINGS frames", context do
      socket = SimpleH2Client.setup_connection(context)

      # Give ourselves lots of room on the connection
      SimpleH2Client.send_window_update(socket, 0, 1_000_000)

      # Set our initial stream window size to something small
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 100::32>>)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)

      SimpleH2Client.send_body(socket, 1, true, String.duplicate("a", 16_384))

      assert {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      assert SimpleH2Client.successful_response?(socket, 1, false)

      # Expect 100 bytes as that is our initial stream window
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 100)}

      # Grow the stream window by 100k and observe that we get everything else
      SimpleH2Client.send_window_update(socket, 1, 100_000)
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 16_284)}
    end

    test "adjusts existing stream send windows based on SETTINGS frames", context do
      socket = SimpleH2Client.setup_connection(context)

      # Give ourselves lots of room on the connection
      SimpleH2Client.send_window_update(socket, 0, 1_000_000)

      # Set our initial stream window size to something small
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 100::32>>)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/echo", context.port)

      SimpleH2Client.send_body(socket, 1, true, String.duplicate("a", 16_384))

      assert {:ok, 0, _} = SimpleH2Client.recv_window_update(socket)
      assert SimpleH2Client.successful_response?(socket, 1, false)

      # Expect 100 bytes as that is our initial stream window
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 100)}

      # Shrink the window to 10 (this should give our open stream a window of -90)
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 10::32>>)

      # Grow our window to 110 (this should give our open stream a window of 10)
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 110::32>>)

      # We expect to see those 10 bytes come over
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, false, String.duplicate("a", 10)}

      # Finally, grow our window to 100k and observe the rest of our stream come over
      SimpleH2Client.exchange_client_settings(socket, <<4::16, 100_000::32>>)

      # We expect to see those 10 bytes come over
      assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, String.duplicate("a", 16_274)}
    end
  end

  describe "CONTINUATION frames" do
    @tag :capture_log
    test "rejects non-CONTINUATION frames received when end_headers is false", context do
      socket = SimpleH2Client.setup_connection(context)

      <<header1::binary-size(20), _header2::binary-size(20), _header3::binary>> =
        headers_for_header_read_test(context)

      SimpleH2Client.send_frame(socket, 1, 1, 1, header1)
      SimpleH2Client.send_frame(socket, 6, 0, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) Expected CONTINUATION frame (RFC9113§6.10)"
    end

    @tag :capture_log
    test "rejects non-CONTINUATION frames received when from other streams", context do
      socket = SimpleH2Client.setup_connection(context)

      <<header1::binary-size(20), header2::binary-size(20), _header3::binary>> =
        headers_for_header_read_test(context)

      SimpleH2Client.send_frame(socket, 1, 1, 1, header1)
      SimpleH2Client.send_frame(socket, 9, 0, 2, header2)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) Expected CONTINUATION frame (RFC9113§6.10)"
    end

    @tag :capture_log
    test "rejects CONTINUATION frames received when not expected", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = headers_for_header_read_test(context)

      SimpleH2Client.send_frame(socket, 9, 4, 1, headers)

      assert SimpleH2Client.recv_goaway_and_close(socket) == {:ok, 0, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTP2.Errors.ConnectionError) Received unexpected CONTINUATION frame (RFC9113§6.10)"
    end
  end

  describe "origin-form request target (no :authority header, RFC9113§8.3.1)" do
    test "derives scheme from :scheme pseudo header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["scheme"] == "https"
    end

    test "uses transport even if it does not match :scheme", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "http"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["scheme"] == "https"
    end

    test "derives host from host header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["host"] == "banana"
    end

    @tag :capture_log
    test "sends 400 if no host header set", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert {:ok, 1, true, [{":status", "400"} | _], _} = SimpleH2Client.recv_headers(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to obtain host and port: No host header"
    end

    test "derives port from host header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "banana:1234"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["port"] == 1234
    end

    test "derives host from host header with ipv6 host", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["host"] == "[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]"
    end

    test "derives host and port from host header with ipv6 host", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "[::1]:1234"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["host"] == "[::1]"
      assert Jason.decode!(body)["port"] == 1234
    end

    @tag :capture_log
    test "sends 400 if port cannot be parsed from host header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "banana:-1234"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert {:ok, 1, true, [{":status", "400"} | _], _} = SimpleH2Client.recv_headers(socket)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Header contains invalid port"
    end

    test "derives port from schema default if no port specified in host header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "banana"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["port"] == 443
    end

    test "sets path and query string properly when no query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "sets path and query string properly when query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components?a=b"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "ignores fragment when no query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components#nope"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "ignores fragment when query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components?a=b#nope"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "handles query strings with question mark characters in them", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components?a=b?c=d"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b?c=d"
    end

    def echo_components(conn) do
      send_resp(
        conn,
        200,
        conn |> Map.take([:scheme, :host, :port, :path_info, :query_string]) |> Jason.encode!()
      )
    end

    @tag :capture_log
    test "returns stream error if a non-absolute path is send", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "path_without_leading_slash"},
        {":scheme", "https"},
        {"host", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Path does not start with /"
    end
  end

  describe "absolute-form request target (with :authority header, RFC9112§3.2.2)" do
    test "derives scheme from :scheme pseudo header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["scheme"] == "https"
    end

    test "uses transport even if it does not match :scheme", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "http"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["scheme"] == "https"
    end

    test "derives host from :authority header when host header agrees", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"},
        {"host", "BANANA:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["host"] == "banana"
    end

    test "derives ipv6 host from :authority header when host header agrees", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {":authority", "[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]:#{context.port}"},
        {"host", "[fedc:ba98:7654:3210:fedc:ba98:7654:3210]:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["host"] == "[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]"
    end

    test "derives port from :authority header when host header agrees", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {":authority", "banana:1234"},
        {"host", "banana:01234"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["port"] == 1234
    end

    test "derives port from schema default if no port specified in host header", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {":authority", "banana"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["port"] == 443
    end

    test "sets path and query string properly when no query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "sets path and query string properly when query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components?a=b"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "ignores fragment when no query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components#nope"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "ignores fragment when query string is present", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components?a=b#nope"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "handles query strings with question mark characters in them", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "/echo_components?a=b?c=d"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b?c=d"
    end

    @tag :capture_log
    test "returns stream error if a non-absolute path is send", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "GET"},
        {":path", "path_without_leading_slash"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}

      assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500
      assert msg == "** (Bandit.HTTP2.Errors.StreamError) Path does not start with /"
    end
  end

  describe "asterisk-form request target (RFC9113§8.3.1 & RFC9112§3.2.4)" do
    test "parse global OPTIONS path correctly", context do
      socket = SimpleH2Client.setup_connection(context)

      headers = [
        {":method", "OPTIONS"},
        {":path", "*"},
        {":scheme", "https"},
        {":authority", "banana:#{context.port}"}
      ]

      SimpleH2Client.send_headers(socket, 1, true, headers)
      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["path_info"] == ["*"]
    end

    def unquote(:*)(conn) do
      echo_components(conn)
    end
  end

  describe "CONNECT requests (RFC9113§8.5)" do
    def no_path_provided(conn) do
      echo_components(conn)
    end

    test "accepts CONNECT requests with only :method and :authority", context do
      socket = SimpleH2Client.setup_connection(context)

      # The server isn't implementing proper CONNECT support, but the plug gets to see the request
      headers = [{":method", "CONNECT"}, {":authority", "www.example.com:80"}]
      SimpleH2Client.send_headers(socket, 1, true, headers)

      assert SimpleH2Client.successful_response?(socket, 1, false)
      {:ok, 1, true, body} = SimpleH2Client.recv_body(socket)
      assert Jason.decode!(body)["host"] == "www.example.com"
      assert Jason.decode!(body)["port"] == 80
      assert Jason.decode!(body)["path_info"] == []
    end

    @tag :capture_log
    test "rejects CONNECT requests which are not in that form", context do
      for extra_headers <- [
            [{":scheme", "https"}, {":path", "/"}, {":authority", "www.example.com:80"}],
            [{":scheme", "https"}, {":authority", "www.example.com:80"}],
            [{":path", "/"}, {":authority", "www.example.com:80"}],
            [{":authority", "www.example.com"}],
            []
          ] do
        socket = SimpleH2Client.setup_connection(context)

        SimpleH2Client.send_headers(socket, 1, true, [{":method", "CONNECT"} | extra_headers])

        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)
      end
    end
  end

  describe ":method and :path pseudo headers (RFC9113§8.3.1)" do
    setup do
      Process.register(self(), __MODULE__)
      :ok
    end

    def echo_method_and_path(conn) do
      send(__MODULE__, :plug_called)
      send_resp(conn, 200, "#{conn.method} #{conn.request_path}?#{conn.query_string}")
    end

    for {description, method} <- [
          {"contains a space", "GE T"},
          {"contains a tab", "GE\tT"},
          {"contains a delimiter", "GET/1"},
          {"contains a non-ASCII byte", "G\xC3\x89T"},
          {"is empty", ""}
        ] do
      @invalid_method method

      @tag :capture_log
      test "returns a stream error if :method #{description}", context do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", @invalid_method},
          {":path", "/echo_method_and_path"},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)
        refute_received :plug_called

        assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

        assert msg ==
                 "** (Bandit.HTTP2.Errors.StreamError) Received invalid :method (RFC9113§8.3.1)"
      end
    end

    for {description, path} <- [
          {"contains a space", "/echo_method_and_path/a b"},
          {"contains a tab", "/echo_method_and_path/a\tb"}
        ] do
      @invalid_path path

      @tag :capture_log
      test "returns a stream error if :path #{description}", context do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", "GET"},
          {":path", @invalid_path},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.recv_rst_stream(socket) == {:ok, 1, 1}
        assert SimpleH2Client.connection_alive?(socket)
        refute_received :plug_called

        assert_receive {:log, %{level: :error, msg: {:string, msg}, meta: %{stream_id: 1}}}, 500

        assert msg ==
                 "** (Bandit.HTTP2.Errors.StreamError) Received invalid :path (RFC9113§8.3.1)"
      end
    end

    test "accepts any token as :method, and percent-encoded or non-ASCII bytes in :path",
         context do
      for method <- ["GET", "PURGE", "M-SEARCH"],
          path <- [
            "/echo_method_and_path/a%20b?a=b%20c",
            "/echo_method_and_path/caf\xC3\xA9?q=\xC3\xA9"
          ] do
        socket = SimpleH2Client.setup_connection(context)

        headers = [
          {":method", method},
          {":path", path},
          {":scheme", "https"},
          {":authority", "localhost:#{context.port}"}
        ]

        SimpleH2Client.send_headers(socket, 1, true, headers)

        assert SimpleH2Client.successful_response?(socket, 1, false)
        assert SimpleH2Client.recv_body(socket) == {:ok, 1, true, "#{method} #{path}"}
        assert_receive :plug_called
      end
    end
  end

  describe "max_concurrent_streams flag" do
    @tag read_timeout: 100
    test "refuses streams when max_concurrent_streams limit is exceeded", context do
      context =
        context
        |> https_server(http_2_options: [default_local_settings: [max_concurrent_streams: 2]])
        |> Enum.into(context)

      port = context.port

      socket = setup_connection_with_custom_settings(context)

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 1, :get, "/slow_body_response", port)

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 3, :get, "/slow_body_response", port, send_ctx)

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 5, :get, "/slow_body_response", port, send_ctx)

      t0 = for _ <- 1..3, do: SimpleH2Client.recv_frame(socket)

      # Now fourth stream should be accepted since we're below the limit again
      SimpleH2Client.send_simple_headers(socket, 7, :get, "/echo", context.port, send_ctx)

      t1 = for _ <- 1..5, do: SimpleH2Client.recv_frame(socket)

      t0
      |> Enum.concat(t1)
      |> assert
      ~> in_any_order([
        {:ok, :headers, integer(), 1, string()},
        {:ok, :data, integer(), 1, "OK"},
        {:ok, :headers, integer(), 3, string()},
        {:ok, :data, integer(), 3, "OK"},
        {:ok, :rst_stream, 0, 5, <<7::32>>},
        {:ok, :headers, integer(), 7, string()},
        {:ok, :data, integer(), 7, "OK"}
      ])

      assert Transport.recv(socket, 0) == {:error, :closed}
    end

    @tag read_timeout: 100
    test "allows new streams after previous streams complete", context do
      context =
        context
        |> https_server(http_2_options: [default_local_settings: [max_concurrent_streams: 2]])
        |> Enum.into(context)

      port = context.port

      socket = setup_connection_with_custom_settings(context)

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 1, :get, "/slow_body_response", port)

      {:ok, send_ctx} =
        SimpleH2Client.send_simple_headers(socket, 3, :get, "/slow_body_response", port, send_ctx)

      t0 = for _ <- 1..2, do: SimpleH2Client.recv_frame(socket)

      SimpleH2Client.send_simple_headers(socket, 5, :get, "/slow_body_response", port, send_ctx)

      t1 = for _ <- 1..5, do: SimpleH2Client.recv_frame(socket)

      t0
      |> Enum.concat(t1)
      |> assert
      ~> in_any_order([
        {:ok, :headers, integer(), 1, string()},
        {:ok, :headers, integer(), 3, string()},
        {:ok, :headers, integer(), 5, string()},
        {:ok, :data, integer(), 1, "OK"},
        {:ok, :data, integer(), 3, "OK"},
        {:ok, :data, integer(), 5, "OK"},
        {:ok, :goaway, 0, 0, <<5::32, 0::32>>}
      ])

      assert Transport.recv(socket, 0) == {:error, :closed}
    end

    def slow_body_response(conn) do
      Process.sleep(50)
      conn |> send_resp(200, "OK")
    end

    # Helper function to set up connection when server has custom settings
    defp setup_connection_with_custom_settings(context) do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      SimpleH2Client.exchange_client_settings(socket)
      socket
    end
  end

  # GHSA-c3g7-2pg5-qvwh and related HTTP/2 hardening
  describe "HTTP/2 limits hardening" do
    setup do
      Process.register(self(), __MODULE__)
      :ok
    end

    def hold_open(conn) do
      receive do
        :never -> :ok
      after
        5_000 -> :ok
      end

      send_resp(conn, 200, "OK")
    end

    def hold_reading(conn) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 200, "OK")
    end

    def timed_read(conn) do
      started = System.monotonic_time(:millisecond)
      result = Plug.Conn.read_body(conn, read_timeout: 500)
      elapsed = System.monotonic_time(:millisecond) - started
      send(__MODULE__, {:read_done, elapsed, elem(result, 0)})
      send_resp(conn, 200, "OK")
    end

    def small_response(conn), do: send_resp(conn, 200, "OK")

    defp request_headers(path, port),
      do: [
        {":method", "GET"},
        {":path", path},
        {":scheme", "https"},
        {":authority", "localhost:#{port}"}
      ]

    defp recv_until(socket, type) do
      case SimpleH2Client.recv_frame(socket) do
        {:ok, ^type, _flags, _stream_id, _body} = frame -> frame
        {:ok, _other, _flags, _stream_id, _body} -> recv_until(socket, type)
      end
    end

    @tag :capture_log
    test "resets a stream which sends DATA beyond its receive window (GHSA-c3g7-2pg5-qvwh)",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_open", context[:port])

      # The plug never reads the body, so no window is ever returned to the client. The initial
      # stream window is 65_535 bytes, so the fifth 16_384 byte frame overruns it
      chunk = String.duplicate("a", 16_384)
      Enum.each(1..5, fn _ -> SimpleH2Client.send_body(socket, 1, false, chunk) end)

      assert {:ok, :rst_stream, 0, 1, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.flow_control_error()

      # The connection itself remains usable
      SimpleH2Client.send_simple_headers(socket, 3, :get, "/small_response", context[:port])
      assert {:ok, :headers, _, 3, _} = recv_until(socket, :headers)
    end

    test "bounds the size of a decoded header list by default (GHSA-7gfj-7gvq-3xqj)", context do
      socket = SimpleH2Client.setup_connection(context)

      cookie = String.duplicate("a", 4_000)
      ctx = HPAX.new(4096)

      {first, ctx} =
        (request_headers("/small_response", context[:port]) ++ [{"cookie", cookie}])
        |> Enum.map(fn {k, v} -> {:store, k, v} end)
        |> HPAX.encode(ctx)

      # Every further reference to the same table entry is a single byte on the wire, but
      # contributes the entire value to the decoded header list
      refs =
        Enum.map_reduce(1..80, ctx, fn _, ctx ->
          HPAX.encode([{:store, "cookie", cookie}], ctx)
        end)
        |> elem(0)

      block = IO.iodata_to_binary([first | refs])
      SimpleH2Client.send_frame(socket, 1, 0x05, 1, block)

      assert {:ok, :rst_stream, 0, 1, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.enhance_your_calm()
    end

    test "caps the response header table regardless of the client's setting (GHSA-47x4-3fxf-82fr)",
         context do
      socket = SimpleH2Client.tls_client(context)
      SimpleH2Client.exchange_prefaces(socket)
      # SETTINGS_HEADER_TABLE_SIZE = 1_000_000
      SimpleH2Client.exchange_client_settings(socket, <<1::16, 1_000_000::32>>)

      block_size = fn stream_id, path ->
        SimpleH2Client.send_headers(
          socket,
          stream_id,
          true,
          request_headers(path, context[:port])
        )

        {:ok, :headers, _flags, ^stream_id, block} = recv_until(socket, :headers)
        byte_size(block)
      end

      first = block_size.(1, "/header_a")
      # A header larger than the capped table empties it; a table sized to the client's setting
      # would have kept the header from the first response
      _ = block_size.(3, "/header_big")
      third = block_size.(5, "/header_a")

      assert first > 100
      assert third > 100
    end

    def header_a(conn),
      do: conn |> put_resp_header("x-a", String.duplicate("a", 150)) |> send_resp(200, "")

    def header_big(conn),
      do: conn |> put_resp_header("x-big", String.duplicate("b", 5_000)) |> send_resp(200, "")

    @tag :capture_log
    test "a refused stream does not corrupt the HPACK state (GHSA-2238-pgfc-w82m)", context do
      context =
        https_server(context,
          thousand_island_options: [read_timeout: 2_000],
          http_2_options: [default_local_settings: [max_concurrent_streams: 1]]
        )

      socket = SimpleH2Client.setup_connection(context)
      ctx = HPAX.new(4096)

      encode = fn headers, ctx ->
        headers |> Enum.map(fn {k, v} -> {:store, k, v} end) |> HPAX.encode(ctx)
      end

      # Stream 1 stays open, waiting on a request body which never arrives, until it is reset
      headers1 =
        List.keyreplace(
          request_headers("/hold_reading", context[:port]),
          ":method",
          0,
          {":method", "POST"}
        )

      {block1, ctx} = encode.(headers1, ctx)
      SimpleH2Client.send_frame(socket, 1, 0x04, 1, IO.iodata_to_binary(block1))

      # Refused for exceeding max_concurrent_streams, but it still adds "x-custom" to the table
      headers = request_headers("/small_response", context[:port]) ++ [{"x-custom", "value"}]
      {block3, ctx} = encode.(headers, ctx)
      SimpleH2Client.send_frame(socket, 1, 0x05, 3, IO.iodata_to_binary(block3))

      assert {:ok, :rst_stream, 0, 3, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.refused_stream()

      SimpleH2Client.send_rst_stream(socket, 1, Bandit.HTTP2.Errors.cancel())
      Process.sleep(100)

      # Encoded against the table as the client sees it, so it refers to entries from stream 3
      {block5, _ctx} = encode.(headers, ctx)
      SimpleH2Client.send_frame(socket, 1, 0x05, 5, IO.iodata_to_binary(block5))

      assert {:ok, :headers, _, 5, _} = recv_until(socket, :headers)
    end

    test "a read timeout is not extended by frames which deliver no data (p2qv)", context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/timed_read", context[:port])

      Enum.each(1..12, fn _ ->
        SimpleH2Client.send_window_update(socket, 1, 1)
        Process.sleep(100)
      end)

      assert_receive {:read_done, elapsed, :more}, 2_000
      assert elapsed < 1_000
    end

    def count_body(conn), do: count_body(conn, 0)

    defp count_body(conn, count) do
      case Plug.Conn.read_body(conn) do
        {:ok, body, conn} -> send_resp(conn, 200, Integer.to_string(count + byte_size(body)))
        {:more, body, conn} -> count_body(conn, count + byte_size(body))
      end
    end

    # Sends `count` copies of a padded DATA frame, waiting for WINDOW_UPDATEs as the client's view
    # of the windows requires
    defp padded_upload(_socket, _frame, 0, _windows), do: :ok

    defp padded_upload(socket, frame, count, {connection_window, stream_window}) do
      size = IO.iodata_length(frame)

      if connection_window >= size and stream_window >= size do
        SimpleH2Client.send_frame(socket, 0, 0x08, 1, frame)
        padded_upload(socket, frame, count - 1, {connection_window - size, stream_window - size})
      else
        recv_padded_upload_window(socket, frame, count, {connection_window, stream_window})
      end
    end

    defp recv_padded_upload_window(socket, frame, count, {connection_window, stream_window}) do
      case SimpleH2Client.recv_window_update(socket) do
        {:ok, 0, increment} ->
          padded_upload(socket, frame, count, {connection_window + increment, stream_window})

        {:ok, 1, increment} ->
          padded_upload(socket, frame, count, {connection_window, stream_window + increment})
      end
    end

    test "gives padding back to the client, so that padded uploads do not stall", context do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/count_body", context[:port])

      # 1 byte of data, plus the Pad Length byte and 255 bytes of padding. In all, 2MiB of window
      frame = [<<255>>, "a", :binary.copy(<<0>>, 255)]
      padded_upload(socket, frame, 8_192, {65_535, 65_535})
      SimpleH2Client.send_body(socket, 1, true, "")

      assert {:ok, :headers, _, 1, _} = recv_until(socket, :headers)
      assert {:ok, :data, _, 1, "8192"} = recv_until(socket, :data)
    end

    @tag :capture_log
    test "counts padding against the stream receive window (GHSA-c3g7-2pg5-qvwh)", context do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_open", context[:port])

      # Each frame carries no data, but costs 256 bytes of window. The 256th one overruns the
      # initial stream window of 65_535 bytes
      frame = [<<255>>, :binary.copy(<<0>>, 255)]
      Enum.each(1..256, fn _ -> SimpleH2Client.send_frame(socket, 0, 0x08, 1, frame) end)

      assert {:ok, :rst_stream, 0, 1, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.flow_control_error()
    end

    test "does not queue empty DATA frames to a stream (GHSA-c3g7-2pg5-qvwh)", context do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_open", context[:port])

      Enum.each(1..5_000, fn _ -> SimpleH2Client.send_body(socket, 1, false, "") end)

      SimpleH2Client.send_frame(socket, 6, 0, 0, <<1::64>>)
      assert {:ok, :ping, 1, 0, <<1::64>>} = recv_until(socket, :ping)
    end

    def wait_then_count_body(conn) do
      send(__MODULE__, {:plug_pid, self()})

      receive do
        :go -> :ok
      end

      {:message_queue_len, queued} = Process.info(self(), :message_queue_len)
      send(__MODULE__, {:queued, queued})
      count_body(conn)
    end

    test "buffers tiny DATA frames for a stream which does not read (GHSA-c3g7-2pg5-qvwh)",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(
        socket,
        1,
        :post,
        "/wait_then_count_body",
        context[:port]
      )

      assert_receive {:plug_pid, plug_pid}, 1_000

      # Well within the stream window, but each frame would be a message to the stream
      Enum.each(1..1_500, fn _ -> SimpleH2Client.send_body(socket, 1, false, "a") end)
      SimpleH2Client.send_body(socket, 1, true, "")

      # Once the PING is answered, the connection has handled every frame above
      SimpleH2Client.send_frame(socket, 6, 0, 0, <<1::64>>)
      assert {:ok, :ping, 1, 0, <<1::64>>} = recv_until(socket, :ping)

      send(plug_pid, :go)
      assert_receive {:queued, queued}, 1_000
      assert queued <= 20

      # The buffered DATA still reaches the plug, in full and in order
      assert {:ok, :headers, _, 1, _} = recv_until(socket, :headers)
      assert {:ok, :data, _, 1, "1500"} = recv_until(socket, :data)
    end

    @tag :capture_log
    test "bounds the WINDOW_UPDATEs queued to a stream which does not read (GHSA-j363-h72p-296m)",
         context do
      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_open", context[:port])

      Enum.each(1..1_500, fn _ -> SimpleH2Client.send_window_update(socket, 1, 1) end)

      # Only the stream is reset; the connection and its other streams carry on
      assert {:ok, :rst_stream, 0, 1, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.enhance_your_calm()

      SimpleH2Client.send_simple_headers(socket, 3, :get, "/small_response", context[:port])
      assert {:ok, :headers, _, 3, _} = recv_until(socket, :headers)
    end

    @tag :capture_log
    test "limits the rate of SETTINGS frames (GHSA-j363-h72p-296m)", context do
      socket = SimpleH2Client.setup_connection(context)

      Enum.each(1..101, fn n ->
        # Alternate the initial window size, so that each frame changes it
        SimpleH2Client.send_frame(socket, 4, 0, 0, <<4::16, 65_535 + rem(n, 2)::32>>)
      end)

      assert {:ok, :goaway, 0, 0, <<_last_stream_id::32, code::32>>} =
               recv_until(socket, :goaway)

      assert code == Bandit.HTTP2.Errors.enhance_your_calm()
    end

    @tag :capture_log
    test "GOAWAY reports streams started earlier in the same read (GHSA-2238-pgfc-w82m)",
         context do
      socket = SimpleH2Client.setup_connection(context)
      frames = headers_frames([1, 3, 5], "/small_response", context[:port])

      # An unexpected CONTINUATION frame is a connection error
      Transport.send(socket, [frames, <<0::24, 9, 0x04, 0::1, 7::31>>])

      assert {:ok, :goaway, 0, 0, <<last_stream_id::32, code::32>>} =
               recv_until(socket, :goaway)

      assert last_stream_id == 5
      assert code == Bandit.HTTP2.Errors.protocol_error()
    end

    @tag :capture_log
    test "rejects DATA on an idle stream as a connection error at the stream limit", context do
      context =
        https_server(context,
          thousand_island_options: [read_timeout: 2_000],
          http_2_options: [default_local_settings: [max_concurrent_streams: 1]]
        )

      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_reading", context[:port])
      SimpleH2Client.send_body(socket, 3, false, "a")

      assert {:ok, :goaway, 0, 0, <<last_stream_id::32, code::32>>} =
               recv_until(socket, :goaway)

      assert last_stream_id == 1
      assert code == Bandit.HTTP2.Errors.protocol_error()
    end

    @tag :capture_log
    test "a refused stream cannot be opened again later", context do
      context =
        https_server(context,
          thousand_island_options: [read_timeout: 2_000],
          http_2_options: [default_local_settings: [max_concurrent_streams: 1]]
        )

      socket = SimpleH2Client.setup_connection(context)
      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_reading", context[:port])
      SimpleH2Client.send_simple_headers(socket, 3, :get, "/small_response", context[:port])

      assert {:ok, :rst_stream, 0, 3, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.refused_stream()

      SimpleH2Client.send_rst_stream(socket, 1, Bandit.HTTP2.Errors.cancel())
      Process.sleep(100)

      SimpleH2Client.send_simple_headers(socket, 3, :get, "/small_response", context[:port])
      SimpleH2Client.send_simple_headers(socket, 5, :get, "/small_response", context[:port])

      assert {:ok, :headers, _, 5, _} = recv_until(socket, :headers)
    end

    defp headers_frames(stream_ids, path, port) do
      {frames, _ctx} =
        Enum.map_reduce(stream_ids, HPAX.new(4096), fn stream_id, ctx ->
          {block, ctx} =
            request_headers(path, port)
            |> Enum.map(fn {k, v} -> {:store, k, v} end)
            |> HPAX.encode(ctx)

          block = IO.iodata_to_binary(block)
          {[<<byte_size(block)::24, 1, 0x05, 0::1, stream_id::31>>, block], ctx}
        end)

      frames
    end

    test "a refused stream in the same read keeps earlier streams counted (GHSA-q48c-59mm-jx3c)",
         context do
      context =
        https_server(context,
          thousand_island_options: [read_timeout: 2_000],
          http_2_options: [default_local_settings: [max_concurrent_streams: 2]]
        )

      socket = SimpleH2Client.setup_connection(context)
      Transport.send(socket, headers_frames([1, 3, 5], "/hold_open", context[:port]))

      assert {:ok, :rst_stream, 0, 5, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.refused_stream()

      # Streams 1 and 3 are still open, so the limit still applies
      SimpleH2Client.send_simple_headers(socket, 7, :get, "/small_response", context[:port])

      assert {:ok, :rst_stream, 0, 7, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.refused_stream()
    end

    test "limits concurrent streams by default (GHSA-fmr8-qrvr-4ww5)", context do
      context = https_server(context, thousand_island_options: [read_timeout: 2_000])
      socket = SimpleH2Client.setup_connection(context)

      stream_ids = Enum.map(0..500, &(2 * &1 + 1))
      Transport.send(socket, headers_frames(stream_ids, "/hold_open", context[:port]))

      assert {:ok, :rst_stream, 0, 1001, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.refused_stream()
    end

    test "does not advertise a connection receive window beyond its target (GHSA-pxfw-2r8w-g3jv)",
         context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_reading", context[:port])
      SimpleH2Client.send_body(socket, 1, true, "a")

      assert {:ok, 0, increment} = SimpleH2Client.recv_window_update(socket)
      assert 65_535 - 1 + increment == 16_777_216
    end

    @tag :capture_log
    test "resets a stream which sends DATA after END_STREAM", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_open", context[:port])
      SimpleH2Client.send_body(socket, 1, true, "a")
      SimpleH2Client.send_body(socket, 1, false, "b")

      assert {:ok, :rst_stream, 0, 1, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.stream_closed()
    end

    @tag :capture_log
    test "resets a stream which sends HEADERS after END_STREAM", context do
      socket = SimpleH2Client.setup_connection(context)

      SimpleH2Client.send_simple_headers(socket, 1, :post, "/hold_open", context[:port])
      SimpleH2Client.send_body(socket, 1, true, "a")
      SimpleH2Client.send_headers(socket, 1, true, [{"x-trailer", "a"}])

      assert {:ok, :rst_stream, 0, 1, <<code::32>>} = recv_until(socket, :rst_stream)
      assert code == Bandit.HTTP2.Errors.stream_closed()
    end
  end
end
