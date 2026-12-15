defmodule WebSocketProtocolTest do
  use ExUnit.Case, async: true
  use ServerHelpers

  import ExUnit.CaptureLog

  setup :http_server

  def call(conn, _opts) do
    conn = Plug.Conn.fetch_query_params(conn)
    websock = conn.query_params["websock"] |> String.to_atom()
    compress = conn.query_params["compress"]

    timeout =
      case conn.query_params["timeout"] do
        nil -> []
        "infinity" -> [timeout: :infinity]
        timeout -> [timeout: String.to_integer(timeout)]
      end

    validate_utf8 =
      case conn.query_params["validate_utf8"] do
        nil -> []
        validate_utf8 -> [validate_utf8: validate_utf8 == "true"]
      end

    Plug.Conn.upgrade_adapter(
      conn,
      :websocket,
      {websock, conn.params, [compress: compress] ++ timeout ++ validate_utf8}
    )
  end

  # These websocks are used throughout these tests, so declare them top-level
  defmodule EchoWebSock do
    use NoopWebSock
    def handle_in({data, opcode: opcode}, state), do: {:push, {opcode, data}, state}
    def handle_control({data, opcode: opcode}, state), do: {:push, {opcode, data}, state}
  end

  defmodule TerminateWebSock do
    use NoopWebSock
    def terminate(reason, _state), do: WebSocketProtocolTest.send(reason)
  end

  setup do
    Process.register(self(), __MODULE__)
    :ok
  end

  def send(msg), do: send(__MODULE__, msg)

  describe "packet-level frame splitting / merging" do
    test "it should handle cases where the frames arrives in small chunks", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      # Send text frame one byte at a time
      (<<8::4, 1::4, 1::1, 2::7, 0::32>> <> "OK")
      |> Stream.unfold(fn
        <<>> -> nil
        <<byte::binary-size(1), rest::binary>> -> {byte, rest}
      end)
      |> Enum.each(fn byte -> Transport.send(client, byte) end)

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}
    end

    test "it should handle cases where a full and partial frame arrive in the same packet",
         context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      # Send one and a half frames
      Transport.send(client, <<8::4, 1::4, 1::1, 2::7, 0::32>> <> "OK" <> <<8::4, 1::4>>)
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}

      # Now send the rest of the second frame
      Transport.send(client, <<1::1, 2::7, 0::32>> <> "OK")

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}
    end

    test "it should handle cases where multiple frames arrive in the same packet", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      # Send two text frames at once one byte at a time
      Transport.send(
        client,
        <<8::4, 1::4, 1::1, 2::7, 0::32>> <> "OK" <> <<8::4, 1::4, 1::1, 2::7, 0::32>> <> "OK"
      )

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}
    end
  end

  describe "s/m/l frame sizes" do
    test "small (7 bit) frames are received properly", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      SimpleWebSocketClient.send_text_frame(client, "OK")

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}
    end

    test "mid-sized (16 bit) frames are received properly", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      payload = String.duplicate("0123456789", 1_000)
      SimpleWebSocketClient.send_text_frame(client, payload)

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, payload}
    end

    test "large-sized (64 bit) frames are received properly", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      payload = String.duplicate("0123456789", 100_000)
      SimpleWebSocketClient.send_text_frame(client, payload)
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, payload}
    end

    test "over-sized frames are rejected", context do
      output =
        capture_log(fn ->
          context = http_server(context, websocket_options: [max_frame_size: 2_000_000])
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          payload = String.duplicate("0123456789", 200_001)
          SimpleWebSocketClient.send_text_frame(client, payload)
          Process.sleep(500)
        end)

      assert_receive {:error, :max_frame_size_exceeded}, 500
      assert output =~ "{:deserializing, :max_frame_size_exceeded}"
    end
  end

  describe "frame fragmentation" do
    test "handle_in is called once when fragmented text frames are sent", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      payload = String.duplicate("0123456789", 1_000)
      SimpleWebSocketClient.send_text_frame(client, payload, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, payload, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, payload)

      expected_payload = String.duplicate(payload, 3)
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, expected_payload}
    end

    test "handle_in is called once when fragmented binary frames are sent", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      payload = String.duplicate("0123456789", 1_000)
      SimpleWebSocketClient.send_binary_frame(client, payload, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, payload, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, payload)

      expected_payload = String.duplicate(payload, 3)
      assert SimpleWebSocketClient.recv_binary_frame(client) == {:ok, expected_payload}
    end

    test "zero byte fin continuation frames are accepted", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      payload = String.duplicate("0123456789", 1_000)
      SimpleWebSocketClient.send_binary_frame(client, payload, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, payload, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, <<>>)

      expected_payload = String.duplicate(payload, 2)
      assert SimpleWebSocketClient.recv_binary_frame(client) == {:ok, expected_payload}
    end

    test "empty non-final continuation frames do not grow fragment state" do
      # Regression guard for GHSA-pf94-94m9-536p: an empty fragment must not add
      # an iodata cell (invisible to max_fragmented_message_size) to the accumulator
      connection = %Bandit.WebSocket.Connection{
        websock: EchoWebSock,
        fragment_frame: %Bandit.WebSocket.Frame.Text{fin: false, data: ["AB"]},
        fragment_size: 2
      }

      frame = %Bandit.WebSocket.Frame.Continuation{fin: false, data: <<>>}

      assert {:continue,
              %{
                fragment_frame: %{data: ["AB"]},
                fragment_size: 2,
                fragment_pending: [],
                fragment_pending_count: 0
              }} = Bandit.WebSocket.Connection.handle_frame(frame, nil, connection)
    end

    defmodule PidReportingEchoWebSock do
      use NoopWebSock

      def init(state) do
        WebSocketProtocolTest.send({:websock_pid, self()})
        {:ok, state}
      end

      def handle_in({data, opcode: opcode}, state), do: {:push, {opcode, data}, state}
    end

    # A masked frame with a zero mask, so that the payload goes on the wire as is
    defp zero_masked_frame(fin, opcode, payload) when byte_size(payload) <= 125,
      do: <<fin::1, 0::3, opcode::4, 1::1, byte_size(payload)::7, 0::32, payload::binary>>

    test "many 1 byte continuation frames do not hold memory far above the message size",
         context do
      # Regression test for GHSA-cpx7-qf6w-jc63: each non-final 1 byte continuation frame was
      # kept as a separate binary, which cost ~150 bytes of memory per byte of payload
      client = SimpleWebSocketClient.tcp_client(context)

      # Use a long timeout, so that a slow test machine does not close the connection between
      # batches of fragments
      SimpleWebSocketClient.http1_handshake(client, PidReportingEchoWebSock, timeout: "5000")
      assert_receive {:websock_pid, pid}, 500

      fragments = 200_000
      SimpleWebSocketClient.send_binary_frame(client, <<0>>, 0x0)

      expected =
        for chunk <- Enum.chunk_every(1..fragments, 10_000), into: <<0>> do
          payload = for i <- chunk, into: <<>>, do: <<rem(i, 256)>>
          Transport.send(client, for(<<b <- payload>>, do: zero_masked_frame(0, 0x0, <<b>>)))
          payload
        end

      # A ping round trip tells us that the server has processed all the fragments
      SimpleWebSocketClient.send_ping_frame(client, "sync")
      assert SimpleWebSocketClient.recv_pong_frame(client) == {:ok, "sync"}

      :erlang.garbage_collect(pid)
      {:memory, heap_bytes} = Process.info(pid, :memory)
      {:binary, binaries} = Process.info(pid, :binary)
      binary_bytes = binaries |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      # Before the fix this was ~30 MB for 200 KB of payload
      assert heap_bytes + binary_bytes < 2_000_000

      # The message must still be correct when the coalesced fragments are put together
      SimpleWebSocketClient.send_continuation_frame(client, "end")
      assert SimpleWebSocketClient.recv_binary_frame(client) == {:ok, expected <> "end"}
    end

    test "max_fragmented_message_size counts 1 byte continuation frames correctly", context do
      output =
        capture_log(fn ->
          context = http_server(context, websocket_options: [max_fragmented_message_size: 5_000])
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock, timeout: "5000")

          SimpleWebSocketClient.send_binary_frame(client, "A", 0x0)
          Transport.send(client, :binary.copy(zero_masked_frame(0, 0x0, "B"), 4_999))

          # We should still be alive here, with exactly 5000 bytes received
          SimpleWebSocketClient.send_ping_frame(client, "sync")
          assert SimpleWebSocketClient.recv_pong_frame(client) == {:ok, "sync"}
          refute_receive {:error, "Received oversize fragmented message"}, 50

          # This should send us over the edge
          Transport.send(client, zero_masked_frame(0, 0x0, "B"))
          assert_receive {:error, "Received oversize fragmented message"}, 500
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received oversize fragmented message"

      refute output =~ ~s[** (stop) "Received oversize fragmented message"]
    end

    test "zero byte non-fin continuation frames are accepted", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      SimpleWebSocketClient.send_binary_frame(client, "AB", 0x0)

      for _ <- 1..3 do
        SimpleWebSocketClient.send_continuation_frame(client, <<>>, 0x0)
      end

      SimpleWebSocketClient.send_continuation_frame(client, "CD")

      assert SimpleWebSocketClient.recv_binary_frame(client) == {:ok, "ABCD"}
    end

    test "max_fragmented_message_size enforced for continuation frames", context do
      output =
        capture_log(fn ->
          context =
            http_server(context, websocket_options: [max_fragmented_message_size: 2_000_000])

          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          payload = String.duplicate("0123456789", 99_999)
          SimpleWebSocketClient.send_binary_frame(client, payload, 0x0)
          SimpleWebSocketClient.send_continuation_frame(client, payload, 0x0)

          # We should still be alive here
          refute_receive {:error, "Received oversize fragmented message"}, 50

          # This should send us over the edge
          SimpleWebSocketClient.send_continuation_frame(client, payload, 0x0)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received oversize fragmented message"}, 500

          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received oversize fragmented message"

      refute output =~ ~s[** (stop) "Received oversize fragmented message"]
    end

    test "max_fragmented_message_size enforced for continuation fin frames", context do
      output =
        capture_log(fn ->
          context =
            http_server(context, websocket_options: [max_fragmented_message_size: 2_000_000])

          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          payload = String.duplicate("0123456789", 99_999)
          SimpleWebSocketClient.send_binary_frame(client, payload, 0x0)

          SimpleWebSocketClient.send_continuation_frame(client, payload, 0x0)

          # We should still be alive here
          refute_receive {:error, "Received oversize fragmented message"}, 50

          # This should send us over the edge
          SimpleWebSocketClient.send_continuation_frame(client, payload)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received oversize fragmented message"}, 500

          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received oversize fragmented message"

      refute output =~ ~s[** (stop) "Received oversize fragmented message"]
    end

    # The first fragment is subject to the limit as well. It used to be stored unchecked, and the
    # limit only applied once a continuation frame arrived
    for {opcode, send_frame} <- [text: :send_text_frame, binary: :send_binary_frame] do
      test "max_fragmented_message_size enforced for an opening #{opcode} fragment", context do
        output =
          capture_log(fn ->
            context =
              http_server(context, websocket_options: [max_fragmented_message_size: 1_000])

            client = SimpleWebSocketClient.tcp_client(context)
            SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

            payload = String.duplicate("0123456789", 101)
            apply(SimpleWebSocketClient, unquote(send_frame), [client, payload, 0x0])

            # Get the error that terminate saw, to ensure we're closing for the expected reason
            assert_receive {:error, "Received oversize fragmented message"}, 500

            assert SimpleWebSocketClient.recv_connection_close_frame(client) ==
                     {:ok, <<1009::16>>}

            # Verify that the server didn't send any extraneous frames
            assert SimpleWebSocketClient.connection_closed_for_reading?(client)
            Process.sleep(500)
          end)

        assert output =~ "Received oversize fragmented message"

        refute output =~ ~s[** (stop) "Received oversize fragmented message"]
      end
    end
  end

  describe "compressed frames" do
    test "negotiates compression if globally configured to", context do
      client = SimpleWebSocketClient.tcp_client(context)

      assert {:ok,
              [
                "sec-websocket-extensions: permessage-deflate",
                "cache-control: max-age=0, private, must-revalidate"
              ]} =
               SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      deflated_payload = <<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>
      SimpleWebSocketClient.send_text_frame(client, deflated_payload, 0xC)

      assert SimpleWebSocketClient.recv_deflated_text_frame(client) == {:ok, deflated_payload}
    end

    test "does not negotiate compression if not globally configured to", context do
      context = http_server(context, websocket_options: [compress: false])
      client = SimpleWebSocketClient.tcp_client(context)

      assert {:ok, ["cache-control: max-age=0, private, must-revalidate"]} =
               SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      SimpleWebSocketClient.send_text_frame(client, "OK")
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "OK"}
    end

    test "correctly decompresses text frames and sends compressed frames back", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      deflated_payload = <<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>
      SimpleWebSocketClient.send_text_frame(client, deflated_payload, 0xC)

      assert SimpleWebSocketClient.recv_deflated_text_frame(client) == {:ok, deflated_payload}
    end

    test "correctly decompresses binary frames and sends compressed frames back", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      deflated_payload = <<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>
      SimpleWebSocketClient.send_binary_frame(client, deflated_payload, 0xC)

      assert SimpleWebSocketClient.recv_deflated_binary_frame(client) == {:ok, deflated_payload}
    end

    test "correctly decompresses fragmented text frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      deflated_payload = <<74, 76, 28, 5>>
      deflated_payload_continuation = <<163, 96, 20, 12>>
      deflated_payload_continuation_2 = <<119, 0, 0>>
      SimpleWebSocketClient.send_text_frame(client, deflated_payload, 0x4)
      SimpleWebSocketClient.send_continuation_frame(client, deflated_payload_continuation, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, deflated_payload_continuation_2)

      deflated_payload = <<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>
      assert SimpleWebSocketClient.recv_deflated_text_frame(client) == {:ok, deflated_payload}
    end

    test "correctly decompresses fragmented binary frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      deflated_payload = <<74, 76, 28, 5>>
      deflated_payload_continuation = <<163, 96, 20, 12>>
      deflated_payload_continuation_2 = <<119, 0, 0>>
      SimpleWebSocketClient.send_binary_frame(client, deflated_payload, 0x4)
      SimpleWebSocketClient.send_continuation_frame(client, deflated_payload_continuation, 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, deflated_payload_continuation_2)

      deflated_payload = <<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>
      assert SimpleWebSocketClient.recv_deflated_binary_frame(client) == {:ok, deflated_payload}
    end

    test "does not compress ping or pong frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      SimpleWebSocketClient.send_ping_frame(client, "OK")

      assert SimpleWebSocketClient.recv_pong_frame(client) == {:ok, "OK"}
      assert SimpleWebSocketClient.recv_ping_frame(client) == {:ok, "OK"}
    end

    test "server sends a 1009 on an overly compressed frame", context do
      output =
        capture_log(fn ->
          zstream = :zlib.open()
          :ok = :zlib.deflateInit(zstream, :default, :deflated, -15, 8, :default)

          deflated_chunks =
            Enum.map(
              1..1_000_000,
              fn _ -> :zlib.deflate(zstream, "aaaaaaaaaa", :none) end
            )

          final_flush = :zlib.deflate(zstream, <<>>, :sync)
          :zlib.close(zstream)
          deflated = IO.iodata_to_binary([deflated_chunks, final_flush])
          trailer_size = byte_size(deflated) - 4
          <<payload::binary-size(^trailer_size), 0x00, 0x00, 0xFF, 0xFF>> = deflated

          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock, [], true)
          SimpleWebSocketClient.send_text_frame(client, payload, 0xC)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received compressed frame inflating too much"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received compressed frame inflating too much"

      refute output =~ ~s[** (stop) "Received compressed frame inflating too much"]
    end

    test "respects max_inflate_ratio for received frames", context do
      # Build a payload which inflates at a ratio of about 10:1; large enough that inflation
      # spans several :zlib.safeInflate/2 calls, but comfortably within the default ratio of 25
      block = for i <- 1..6_000, into: <<>>, do: <<i::32>>
      inflated_payload = :binary.copy(block, 6)

      zstream = :zlib.open()
      :ok = :zlib.deflateInit(zstream, :default, :deflated, -15, 8, :default)
      deflated = zstream |> :zlib.deflate(inflated_payload, :sync) |> IO.iodata_to_binary()
      :zlib.close(zstream)
      payload_size = byte_size(deflated) - 4
      <<payload::binary-size(^payload_size), 0x00, 0x00, 0xFF, 0xFF>> = deflated

      # Ensure that a server with default options is happy to inflate it
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)
      SimpleWebSocketClient.send_binary_frame(client, payload, 0xC)
      assert {:ok, _echoed_payload} = SimpleWebSocketClient.recv_deflated_binary_frame(client)

      output =
        capture_log(fn ->
          # The same payload must be refused by a server configured with a stricter ratio
          context = http_server(context, websocket_options: [max_inflate_ratio: 5])
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock, [], true)
          SimpleWebSocketClient.send_binary_frame(client, payload, 0xC)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received compressed frame inflating too much"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received compressed frame inflating too much"

      refute output =~ ~s[** (stop) "Received compressed frame inflating too much"]
    end

    test "respects max_inflate_size and defaults it to max_frame_size", context do
      # ~10:1 compression, ~144 KiB inflated (~14 KiB on the wire)
      block = for i <- 1..6_000, into: <<>>, do: <<i::32>>
      inflated_payload = :binary.copy(block, 6)

      zstream = :zlib.open()
      :ok = :zlib.deflateInit(zstream, :default, :deflated, -15, 8, :default)
      deflated = zstream |> :zlib.deflate(inflated_payload, :sync) |> IO.iodata_to_binary()
      :zlib.close(zstream)
      payload_size = byte_size(deflated) - 4
      <<payload::binary-size(^payload_size), 0x00, 0x00, 0xFF, 0xFF>> = deflated

      # Wire frame fits easily inside max_frame_size: 50_000 and ratio is well within
      # max_inflate_ratio: 100, but inflated size (~144 KiB) exceeds the default max_inflate_size
      output =
        capture_log(fn ->
          context =
            http_server(context,
              websocket_options: [max_frame_size: 50_000, max_inflate_ratio: 100]
            )

          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock, [], true)
          SimpleWebSocketClient.send_binary_frame(client, payload, 0xC)

          assert_receive {:error, "Received compressed frame inflating too much"}, 500
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received compressed frame inflating too much"

      # Explicitly raising max_inflate_size (or setting 0) allows the same frame
      for max_inflate_size <- [200_000, 0] do
        context =
          http_server(context,
            websocket_options: [
              max_frame_size: 50_000,
              max_inflate_ratio: 100,
              max_inflate_size: max_inflate_size
            ]
          )

        client = SimpleWebSocketClient.tcp_client(context)
        SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)
        SimpleWebSocketClient.send_binary_frame(client, payload, 0xC)
        assert {:ok, _echoed_payload} = SimpleWebSocketClient.recv_deflated_binary_frame(client)
      end

      # Single-chunk finished inflation exceeding max_inflate_size is also refused
      small_inflated = String.duplicate("a", 500)
      zstream = :zlib.open()
      :ok = :zlib.deflateInit(zstream, :default, :deflated, -15, 8, :default)
      small_deflated = zstream |> :zlib.deflate(small_inflated, :sync) |> IO.iodata_to_binary()
      :zlib.close(zstream)
      small_size = byte_size(small_deflated) - 4
      <<small_payload::binary-size(^small_size), 0x00, 0x00, 0xFF, 0xFF>> = small_deflated

      output =
        capture_log(fn ->
          context =
            http_server(context,
              websocket_options: [max_inflate_ratio: 1_000, max_inflate_size: 200]
            )

          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock, [], true)
          SimpleWebSocketClient.send_binary_frame(client, small_payload, 0xC)

          assert_receive {:error, "Received compressed frame inflating too much"}, 500
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1009::16>>}
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received compressed frame inflating too much"
    end

    test "respects deflate_options when deflating frames", context do
      context = http_server(context, websocket_options: [deflate_options: [level: 0]])
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, [], true)

      payload = String.duplicate("a", 1_000)
      SimpleWebSocketClient.send_text_frame(client, payload)

      {:ok, deflated_payload} = SimpleWebSocketClient.recv_deflated_text_frame(client)

      # level: 0 emits stored (uncompressed) blocks, so the deflated payload must be larger
      # than the original; the default level would compress it down to a handful of bytes
      assert byte_size(deflated_payload) > byte_size(payload)

      # Ensure that the payload still inflates back to the original
      zstream = :zlib.open()
      :ok = :zlib.inflateInit(zstream, -15)

      inflated_payload =
        zstream
        |> :zlib.inflate(<<deflated_payload::binary, 0x00, 0x00, 0xFF, 0xFF>>)
        |> IO.iodata_to_binary()

      :zlib.close(zstream)

      assert inflated_payload == payload
    end
  end

  describe "ping frames" do
    test "send a pong per RFC6455§5.5.2", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      SimpleWebSocketClient.send_ping_frame(client, "OK")

      assert SimpleWebSocketClient.recv_pong_frame(client) == {:ok, "OK"}
      assert SimpleWebSocketClient.recv_ping_frame(client) == {:ok, "OK"}
    end

    test "are processed when interleaved with continuation frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      SimpleWebSocketClient.send_text_frame(client, "AB", 0x0)
      SimpleWebSocketClient.send_ping_frame(client, "OK")

      assert SimpleWebSocketClient.recv_pong_frame(client) == {:ok, "OK"}
      assert SimpleWebSocketClient.recv_ping_frame(client) == {:ok, "OK"}

      SimpleWebSocketClient.send_continuation_frame(client, "CD")

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "ABCD"}
    end
  end

  describe "pong frames" do
    test "are processed when interleaved with continuation frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      SimpleWebSocketClient.send_text_frame(client, "AB", 0x0)
      SimpleWebSocketClient.send_pong_frame(client, "OK")

      assert SimpleWebSocketClient.recv_pong_frame(client) == {:ok, "OK"}

      SimpleWebSocketClient.send_continuation_frame(client, "CD")

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "ABCD"}
    end
  end

  describe "server-side connection close" do
    defmodule ServerSideCloseWebSock do
      use NoopWebSock
      def handle_in({"normal", opcode: :text}, state), do: {:stop, :normal, state}
      def handle_in(_data, state), do: {:push, {:text, :erlang.pid_to_list(self())}, state}
    end

    test "server does a proper shutdown handshake when closing a connection", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, ServerSideCloseWebSock)

      # Find out the server process pid
      SimpleWebSocketClient.send_text_frame(client, "whoami")
      {:ok, pid} = SimpleWebSocketClient.recv_text_frame(client)
      pid = pid |> String.to_charlist() |> :erlang.list_to_pid()

      # Get the websock to tell bandit to shut down
      SimpleWebSocketClient.send_text_frame(client, "normal")

      # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}

      # Wait a bit and validate that the server is still very much alive
      Process.sleep(10)
      assert Process.alive?(pid)

      # Now send our half of the handshake and verify that the server has shut down
      SimpleWebSocketClient.send_connection_close_frame(client, 1000)
      Process.sleep(10)
      refute Process.alive?(pid)

      # Verify that the server didn't send any extraneous frames
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
    end
  end

  describe "frames and messages after a server-side close" do
    # Regression tests for GHSA-2v5v-8f9v-xh85: after the WebSock stops the connection, the
    # peer's frames and the process's messages must not get to the WebSock

    defmodule RefuseInInitWebSock do
      use NoopWebSock

      def init(state) do
        WebSocketProtocolTest.send({:websock_pid, self()})
        {:stop, :normal, {4401, "unauthorized"}, state}
      end

      def handle_in(data, state) do
        WebSocketProtocolTest.send({:handle_in, data})
        {:ok, state}
      end

      def handle_info(msg, state) do
        WebSocketProtocolTest.send({:handle_info, msg})
        {:ok, state}
      end

      def handle_control(data, state) do
        WebSocketProtocolTest.send({:handle_control, data})
        {:ok, state}
      end

      def terminate(reason, _state), do: WebSocketProtocolTest.send({:terminate, reason})
    end

    test "frames are not sent to the WebSock after init/1 refuses the connection", context do
      client = SimpleWebSocketClient.tcp_client(context)
      # Use a long timeout, so that the close timer cannot close the connection before the frames
      # below get to the server
      SimpleWebSocketClient.http1_handshake(client, RefuseInInitWebSock, timeout: "2000")
      assert_receive {:websock_pid, pid}, 500
      assert_receive {:terminate, :normal}, 500

      assert SimpleWebSocketClient.recv_connection_close_frame(client) ==
               {:ok, <<4401::16, "unauthorized">>}

      # Ignore the Close frame, and try to use the connection anyway
      SimpleWebSocketClient.send_text_frame(client, "delete_all_users")
      SimpleWebSocketClient.send_binary_frame(client, "delete_all_users")
      SimpleWebSocketClient.send_text_frame(client, "delete_", 0x0)
      SimpleWebSocketClient.send_continuation_frame(client, "all_users")
      SimpleWebSocketClient.send_ping_frame(client, "ping")
      SimpleWebSocketClient.send_pong_frame(client, "pong")
      send(pid, :some_message)

      refute_receive {:handle_in, _}, 100
      refute_receive {:handle_info, _}
      refute_receive {:handle_control, _}
      refute_receive {:terminate, _}

      # The server must not send anything more (such as a pong) after its Close frame
      SimpleWebSocketClient.send_connection_close_frame(client, 1000)
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
      Process.sleep(50)
      refute Process.alive?(pid)
    end

    defmodule StopOnRequestWebSock do
      use NoopWebSock

      def init(state) do
        WebSocketProtocolTest.send({:websock_pid, self()})
        {:ok, state}
      end

      def handle_in({"stop:" <> variant, opcode: :text}, state) do
        case variant do
          "normal" -> {:stop, :normal, state}
          "normal_code" -> {:stop, :normal, 4000, state}
          "normal_code_msg" -> {:stop, :normal, 4000, {:text, "bye"}, state}
          "disconnected" -> {:stop, {:shutdown, :disconnected}, state}
          "restart" -> {:stop, {:shutdown, :restart}, state}
        end
      end

      def handle_in(data, state) do
        WebSocketProtocolTest.send({:handle_in, data})
        {:push, {:text, "ack"}, state}
      end

      def handle_info(msg, state) do
        WebSocketProtocolTest.send({:handle_info, msg})
        {:ok, state}
      end

      def terminate(reason, _state), do: WebSocketProtocolTest.send({:terminate, reason})
    end

    for {variant, close_payload} <- [
          {"normal", <<1000::16>>},
          {"normal_code", <<4000::16>>},
          {"normal_code_msg", <<4000::16>>},
          {"disconnected", <<1000::16>>},
          {"restart", <<1012::16>>}
        ] do
      test "frames are not sent to the WebSock after a #{variant} stop", context do
        client = SimpleWebSocketClient.tcp_client(context)
        SimpleWebSocketClient.http1_handshake(client, StopOnRequestWebSock, timeout: "2000")
        assert_receive {:websock_pid, pid}, 500

        SimpleWebSocketClient.send_text_frame(client, "before")
        assert_receive {:handle_in, {"before", opcode: :text}}, 500
        assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "ack"}

        # Send the stop request and one more frame in the same packet, so that the server
        # reads them both in one handle_data/3 call
        Transport.send(client, [
          zero_masked_frame(1, 0x1, "stop:" <> unquote(variant)),
          zero_masked_frame(1, 0x1, "same packet")
        ])

        assert_receive {:terminate, _reason}, 500

        if unquote(variant) == "normal_code_msg" do
          assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "bye"}
        end

        assert SimpleWebSocketClient.recv_connection_close_frame(client) ==
                 {:ok, unquote(close_payload)}

        SimpleWebSocketClient.send_text_frame(client, "after close")
        send(pid, :some_message)

        refute_receive {:handle_in, _}, 100
        refute_receive {:handle_info, _}
        refute_receive {:terminate, _}

        SimpleWebSocketClient.send_connection_close_frame(client, 1000)
        assert SimpleWebSocketClient.connection_closed_for_reading?(client)
      end
    end

    defmodule StopFromInfoWebSock do
      use NoopWebSock

      def init(state) do
        WebSocketProtocolTest.send({:websock_pid, self()})
        {:ok, state}
      end

      def handle_info(:kick, state), do: {:stop, :normal, state}

      def handle_info(msg, state) do
        WebSocketProtocolTest.send({:handle_info, msg})
        {:ok, state}
      end

      def handle_in(data, state) do
        WebSocketProtocolTest.send({:handle_in, data})
        {:ok, state}
      end
    end

    test "messages are not sent to the WebSock after a stop from handle_info/2", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, StopFromInfoWebSock, timeout: "2000")
      assert_receive {:websock_pid, pid}, 500

      send(pid, :kick)
      send(pid, :after_kick)
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}

      SimpleWebSocketClient.send_text_frame(client, "post as banned user")

      refute_receive {:handle_info, _}, 100
      refute_receive {:handle_in, _}
    end

    defmodule InfinityTimeoutWebSock do
      use NoopWebSock

      def init(state) do
        WebSocketProtocolTest.send({:websock_pid, self()})
        {:ok, state}
      end

      def handle_in({"stop", opcode: :text}, state), do: {:stop, :normal, state}
      def handle_in(_data, state), do: {:ok, state}

      def terminate(reason, _state), do: WebSocketProtocolTest.send({:terminate, reason})
    end

    test "a server close with a WebSock timeout of :infinity runs terminate/2 once", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, InfinityTimeoutWebSock, timeout: "infinity")
      assert_receive {:websock_pid, pid}, 500

      SimpleWebSocketClient.send_text_frame(client, "stop")
      assert_receive {:terminate, :normal}, 500
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}
      Process.sleep(50)
      assert Process.alive?(pid)

      SimpleWebSocketClient.send_connection_close_frame(client, 1000)
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
      refute_receive {:terminate, _}, 100
    end

    test "a client close with a WebSock timeout of :infinity runs terminate/2 once", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, InfinityTimeoutWebSock, timeout: "infinity")
      assert_receive {:websock_pid, _pid}, 500

      SimpleWebSocketClient.send_connection_close_frame(client, 1000)
      assert_receive {:terminate, :remote}, 500
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
      refute_receive {:terminate, _}, 100
    end

    test "a close with a read_timeout of :infinity runs terminate/2 once", context do
      context = http_server(context, thousand_island_options: [read_timeout: :infinity])
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, InfinityTimeoutWebSock)
      assert_receive {:websock_pid, _pid}, 500

      SimpleWebSocketClient.send_text_frame(client, "stop")
      assert_receive {:terminate, :normal}, 500
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}

      SimpleWebSocketClient.send_connection_close_frame(client, 1000)
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
      refute_receive {:terminate, _}, 100
    end

    test "a forged close timeout message does not close an open connection", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, StopOnRequestWebSock, timeout: "2000")
      assert_receive {:websock_pid, pid}, 500

      send(pid, :bandit_websocket_close_timeout)
      send(pid, {:bandit_websocket_close_timeout, make_ref()})

      # The WebSock gets both messages, and the connection stays open
      assert_receive {:handle_info, :bandit_websocket_close_timeout}, 500
      assert_receive {:handle_info, {:bandit_websocket_close_timeout, _ref}}, 500
      SimpleWebSocketClient.send_text_frame(client, "still open")
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "ack"}
      refute_receive {:terminate, _}
    end

    @tag read_timeout: 100
    test "a peer cannot keep a closing connection open with a trickle of frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, StopOnRequestWebSock)
      assert_receive {:websock_pid, pid}, 500

      SimpleWebSocketClient.send_text_frame(client, "stop:normal")
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}

      # Each frame arrives before the 100 ms read timeout, but the connection must still close
      # when the close timeout (equal to the read timeout) has passed. Pong frames are used
      # because they cause no write from the server
      Enum.each(1..10, fn _ ->
        SimpleWebSocketClient.send_pong_frame(client, "keepalive")
        Process.sleep(40)
      end)

      refute Process.alive?(pid)
    end
  end

  describe "client-side connection close" do
    defmodule ClientSideCloseWebSock do
      use NoopWebSock
      def handle_in(_data, state), do: {:push, {:text, :erlang.pid_to_list(self())}, state}
    end

    test "shuts down on dirty client shutdown", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, ClientSideCloseWebSock)

      # Find out the server process pid
      SimpleWebSocketClient.send_text_frame(client, "whoami")
      {:ok, pid} = SimpleWebSocketClient.recv_text_frame(client)
      pid = pid |> String.to_charlist() |> :erlang.list_to_pid()

      # Close the connection from the client
      Transport.close(client)

      # Wait a bit and validate that the server is closed
      Process.sleep(500)
      refute Process.alive?(pid)
    end

    test "returns a corresponding connection close frame on clean client shutdown", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, ClientSideCloseWebSock)

      # Find out the server process pid
      SimpleWebSocketClient.send_text_frame(client, "whoami")
      {:ok, pid} = SimpleWebSocketClient.recv_text_frame(client)
      pid = pid |> String.to_charlist() |> :erlang.list_to_pid()

      # Close the connection from the client
      SimpleWebSocketClient.send_connection_close_frame(client, 1000)

      # Now ensure that we see the server's half of the shutdown handshake
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)

      # Wait a bit and validate that the server is closed
      Process.sleep(500)
      refute Process.alive?(pid)
    end

    test "client closes are are processed when interleaved with continuation frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, ClientSideCloseWebSock)

      # Find out the server process pid
      SimpleWebSocketClient.send_text_frame(client, "whoami")
      {:ok, pid} = SimpleWebSocketClient.recv_text_frame(client)
      pid = pid |> String.to_charlist() |> :erlang.list_to_pid()

      # Note that we don't expect this to send back a pid since it won't make it to the WebSock
      SimpleWebSocketClient.send_text_frame(client, "whoami", 0x0)

      # Close the connection from the client
      SimpleWebSocketClient.send_connection_close_frame(client, 1000)

      # Now ensure that we see the server's half of the shutdown handshake
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)

      # Wait a bit and validate that the server is closed
      Process.sleep(500)
      refute Process.alive?(pid)
    end
  end

  describe "error handling" do
    test "server sends a 1002 on an unexpected continuation frame", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          # This is not allowed by RFC6455§5.4
          SimpleWebSocketClient.send_continuation_frame(client, <<1, 2, 3>>)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received unexpected continuation frame (RFC6455§5.4)"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received unexpected continuation frame (RFC6455§5.4)"

      refute output =~ ~s[** (stop) "Received unexpected continuation frame (RFC6455§5.4)"]
    end

    test "server sends a 1002 on a text frame during continuation", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          SimpleWebSocketClient.send_text_frame(client, <<1, 2, 3>>, 0x0)
          # This is not allowed by RFC6455§5.4
          SimpleWebSocketClient.send_text_frame(client, <<1, 2, 3>>)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received unexpected text frame (RFC6455§5.4)"}, 500

          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received unexpected text frame (RFC6455§5.4)"

      refute output =~ ~s[** (stop) "Received unexpected text frame (RFC6455§5.4)"]
    end

    test "server sends a 1002 on a binary frame during continuation", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          SimpleWebSocketClient.send_binary_frame(client, <<1, 2, 3>>, 0x0)
          # This is not allowed by RFC6455§5.4
          SimpleWebSocketClient.send_binary_frame(client, <<1, 2, 3>>)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received unexpected binary frame (RFC6455§5.4)"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received unexpected binary frame (RFC6455§5.4)"

      refute output =~ ~s[** (stop) "Received unexpected binary frame (RFC6455§5.4)"]
    end

    test "server sends a 1002 on a compressed frame when deflate not negotiated", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          deflated_payload = <<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>
          SimpleWebSocketClient.send_text_frame(client, deflated_payload, 0xC)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received unexpected compressed frame (RFC6455§5.2)"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received unexpected compressed frame (RFC6455§5.2)"

      refute output =~ ~s[** (stop) "Received unexpected compressed frame (RFC6455§5.2)"]
    end

    test "server sends a 1007 on a malformed compressed frame", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock, [], true)

          deflated_payload = <<1, 2, 3>>
          SimpleWebSocketClient.send_text_frame(client, deflated_payload, 0xC)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Inflation error"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1007::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Inflation error"

      refute output =~ ~s[** (stop) "Inflation error"]
    end

    test "server sends a 1007 on a non UTF-8 text frame", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          SimpleWebSocketClient.send_text_frame(client, <<0xE2::8, 0x82::8, 0x28::8>>)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received non UTF-8 text frame (RFC6455§8.1)"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1007::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received non UTF-8 text frame (RFC6455§8.1)"

      refute output =~ ~s[** (stop) "Received non UTF-8 text frame (RFC6455§8.1)"]
    end

    test "server sends a 1007 on fragmented non UTF-8 text frame", context do
      output =
        capture_log(fn ->
          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

          SimpleWebSocketClient.send_text_frame(client, <<0xE2::8>>, 0x0)
          SimpleWebSocketClient.send_continuation_frame(client, <<0x82::8, 0x28::8>>)

          # Get the error that terminate saw, to ensure we're closing for the expected reason
          assert_receive {:error, "Received non UTF-8 text frame (RFC6455§8.1)"}, 500

          # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
          assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1007::16>>}

          # Verify that the server didn't send any extraneous frames
          assert SimpleWebSocketClient.connection_closed_for_reading?(client)
          Process.sleep(500)
        end)

      assert output =~ "Received non UTF-8 text frame (RFC6455§8.1)"

      refute output =~ ~s[** (stop) "Received non UTF-8 text frame (RFC6455§8.1)"]
    end

    test "server does NOT send a 1007 on a non UTF-8 text frame when so configured", context do
      context = http_server(context, websocket_options: [validate_text_frames: false])
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock)

      SimpleWebSocketClient.send_text_frame(client, <<0xE2::8, 0x82::8, 0x28::8>>)

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, <<0xE2::8, 0x82::8, 0x28::8>>}
    end

    test "server does NOT send a 1007 on a non UTF-8 text frame when validate_utf8 is false",
         context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, validate_utf8: false)

      SimpleWebSocketClient.send_text_frame(client, <<0xE2::8, 0x82::8, 0x28::8>>)

      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, <<0xE2::8, 0x82::8, 0x28::8>>}
    end

    @tag :capture_log
    test "server sends a 1007 on a non UTF-8 text frame when validate_utf8 overrides the server",
         context do
      context = http_server(context, websocket_options: [validate_text_frames: false])
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, EchoWebSock, validate_utf8: true)

      SimpleWebSocketClient.send_text_frame(client, <<0xE2::8, 0x82::8, 0x28::8>>)

      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1007::16>>}
    end
  end

  describe "protocol error logging" do
    defmodule MonitoredWebSock do
      use NoopWebSock

      def init(opts) do
        WebSocketProtocolTest.send(self())
        {:ok, opts}
      end

      def terminate(reason, _state), do: WebSocketProtocolTest.send(reason)
    end

    # Process.monitor/1 can return before the monitor has reached the connection process, and a
    # monitor which arrives after that process has gone reports :noproc in place of the exit
    # reason. A reply from the process shows that the monitor is in place
    defp monitor_connection(connection_pid) do
      monitor_ref = Process.monitor(connection_pid)
      _ = :sys.get_state(connection_pid)
      monitor_ref
    end

    @tag :capture_log
    test "frame deserialization errors are short logged by default", context do
      LoggerHelpers.receive_all_log_events(MonitoredWebSock)

      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, MonitoredWebSock)
      assert_receive connection_pid when is_pid(connection_pid), 500
      monitor_ref = monitor_connection(connection_pid)

      # Send a text frame with the RSV2 flag set, which is not allowed by RFC6455§5.2
      SimpleWebSocketClient.send_text_frame(client, "OK", 0xA)

      # Get the error that terminate saw, to ensure we're closing for the expected reason
      assert_receive {:error, "Received unsupported RSV flags 2"}, 500

      # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

      # Verify that the server didn't send any extraneous frames
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)

      # Verify that the error is logged in a controlled manner
      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (exit) {:deserializing, \"Received unsupported RSV flags 2\"}"

      # Verify that the connection process exits quietly, without a crash report
      assert_receive {:DOWN, ^monitor_ref, :process, ^connection_pid,
                      {:shutdown, {:deserializing, "Received unsupported RSV flags 2"}}},
                     500
    end

    @tag :capture_log
    test "frame deserialization errors are not logged if so configured", context do
      context = http_server(context, websocket_options: [log_protocol_errors: false])

      LoggerHelpers.receive_all_log_events(MonitoredWebSock)

      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, MonitoredWebSock)
      assert_receive connection_pid when is_pid(connection_pid), 500
      monitor_ref = monitor_connection(connection_pid)

      # Send a text frame with the RSV2 flag set, which is not allowed by RFC6455§5.2
      SimpleWebSocketClient.send_text_frame(client, "OK", 0xA)

      assert_receive {:error, "Received unsupported RSV flags 2"}, 500
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

      assert_receive {:DOWN, ^monitor_ref, :process, ^connection_pid,
                      {:shutdown, {:deserializing, "Received unsupported RSV flags 2"}}},
                     500

      refute_receive {:log, %{level: :error}}
    end

    # Frames that deserialize correctly but break the protocol are handled the same way
    for {error, close_payload, send_frame, args} <- [
          {"Received non UTF-8 text frame (RFC6455§8.1)", <<1007::16>>, :send_text_frame,
           [<<0xE2::8, 0x82::8, 0x28::8>>]},
          {"Received unexpected continuation frame (RFC6455§5.4)", <<1002::16>>,
           :send_continuation_frame, [<<1, 2, 3>>]},
          {"Received unexpected compressed frame (RFC6455§5.2)", <<1002::16>>, :send_text_frame,
           [<<74, 76, 28, 5, 163, 96, 20, 12, 119, 0, 0>>, 0xC]}
        ] do
      for log_protocol_errors <- [:short, :verbose, false] do
        test "'#{error}' is handled quietly with log_protocol_errors: #{inspect(log_protocol_errors)}",
             context do
          context =
            http_server(context,
              websocket_options: [log_protocol_errors: unquote(log_protocol_errors)]
            )

          LoggerHelpers.receive_all_log_events(MonitoredWebSock)

          client = SimpleWebSocketClient.tcp_client(context)
          SimpleWebSocketClient.http1_handshake(client, MonitoredWebSock)
          assert_receive connection_pid when is_pid(connection_pid), 500
          monitor_ref = monitor_connection(connection_pid)

          {exit_reason, output} =
            with_log(fn ->
              apply(SimpleWebSocketClient, unquote(send_frame), [client | unquote(args)])

              # Get the error that terminate saw, to ensure we're closing for the expected reason
              assert_receive {:error, unquote(error)}, 500

              # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
              assert SimpleWebSocketClient.recv_connection_close_frame(client) ==
                       {:ok, unquote(close_payload)}

              # Verify that the server didn't send any extraneous frames
              assert SimpleWebSocketClient.connection_closed_for_reading?(client)

              assert_receive {:DOWN, ^monitor_ref, :process, ^connection_pid, exit_reason}, 500
              exit_reason
            end)

          # Verify that the connection process exits quietly, without a crash report
          refute output =~ "#{inspect(connection_pid)} terminating"
          assert exit_reason == {:shutdown, unquote(error)}

          # Verify that the error is logged in a controlled manner, if at all
          if unquote(log_protocol_errors) do
            assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
            assert msg == "** (exit) #{inspect(unquote(error))}"
          else
            refute_receive {:log, %{level: :error}}
          end
        end
      end
    end
  end

  describe "timeout conditions" do
    @tag read_timeout: 100
    test "server sends a 1002 if no frames sent at all", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

      # Get the error that terminate saw, to ensure we're closing for the expected reason
      assert_receive :timeout, 1500

      # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

      # Verify that the server didn't send any extraneous frames
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
    end

    @tag read_timeout: 100
    test "server sends a 1002 on timeout between frames", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

      SimpleWebSocketClient.send_text_frame(client, "OK")

      # Get the error that terminate saw, to ensure we're closing for the expected reason
      assert_receive :timeout, 1500

      # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1002::16>>}

      # Verify that the server didn't send any extraneous frames
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
    end

    defmodule TimeoutCloseWebSock do
      use NoopWebSock
      def handle_in({"normal", opcode: :text}, state), do: {:stop, :normal, state}
      def handle_in(_data, state), do: {:push, {:text, :erlang.pid_to_list(self())}, state}
    end

    @tag read_timeout: 100
    test "server times out waiting for client connection close", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, TimeoutCloseWebSock)

      # Find out the server process pid
      SimpleWebSocketClient.send_text_frame(client, "whoami")
      {:ok, pid} = SimpleWebSocketClient.recv_text_frame(client)
      pid = pid |> String.to_charlist() |> :erlang.list_to_pid()

      # Get the websock to tell bandit to shut down
      SimpleWebSocketClient.send_text_frame(client, "normal")

      # Validate that the server has started the shutdown handshake from RFC6455§7.1.2
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}

      # Wait a bit and validate that the server is still very much alive
      Process.sleep(10)
      assert Process.alive?(pid)

      # Now wait for the server to timeout
      Process.sleep(110)

      # Verify that the server has shut down
      refute Process.alive?(pid)

      # Verify that the server didn't send any extraneous frames
      assert SimpleWebSocketClient.connection_closed_for_reading?(client)
    end
  end

  describe "server shutdown" do
    defmodule HandleShutdownStopWebSock do
      use NoopWebSock

      def handle_shutdown(state) do
        {:stop, :normal, {1012, "restarting"}, {:text, "bye"}, state}
      end

      def terminate(reason, _state), do: WebSocketProtocolTest.send({:terminated, reason})
    end

    defmodule HandleShutdownPushWebSock do
      use NoopWebSock

      def handle_shutdown(state) do
        {:push, {:text, "last"}, state}
      end

      def terminate(reason, _state), do: WebSocketProtocolTest.send({:terminated, reason})
    end

    test "sends 1000 by default on server shutdown", context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

      assert :ok = Supervisor.stop(context.server_pid)
      assert_receive :shutdown, 500
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1000::16>>}
    end

    test "respects server-wide websocket_options shutdown_close", context do
      context =
        http_server(context, websocket_options: [shutdown_close: {1012, "server_restarting"}])

      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, TerminateWebSock)

      assert :ok = Supervisor.stop(context[:server_pid])
      assert_receive :shutdown, 500

      assert SimpleWebSocketClient.recv_connection_close_frame(client) ==
               {:ok, <<1012::16, "server_restarting">>}
    end

    test "invokes optional handle_shutdown/1 callback to flush frames and set close detail",
         context do
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, HandleShutdownStopWebSock)

      assert :ok = Supervisor.stop(context.server_pid)
      assert_receive {:terminated, :normal}, 500
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "bye"}

      assert SimpleWebSocketClient.recv_connection_close_frame(client) ==
               {:ok, <<1012::16, "restarting">>}
    end

    test "flushes messages from handle_shutdown/1 and falls back to shutdown_close", context do
      context = http_server(context, websocket_options: [shutdown_close: 1012])
      client = SimpleWebSocketClient.tcp_client(context)
      SimpleWebSocketClient.http1_handshake(client, HandleShutdownPushWebSock)

      assert :ok = Supervisor.stop(context[:server_pid])
      assert_receive {:terminated, :shutdown}, 500
      assert SimpleWebSocketClient.recv_text_frame(client) == {:ok, "last"}
      assert SimpleWebSocketClient.recv_connection_close_frame(client) == {:ok, <<1012::16>>}
    end
  end
end
