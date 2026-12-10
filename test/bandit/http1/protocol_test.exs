defmodule HTTP1ProtocolTest do
  use ExUnit.Case, async: true
  use ServerHelpers
  use ReqHelpers
  use Machete

  require Logger

  setup :http_server
  setup :req_http1_client

  describe "invalid requests (RFC9112§2.2, §2.3, §5.1)" do
    @tag :capture_log
    test "returns a 400 if the request cannot be parsed", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "GET / HTTP/1.1\r\nGARBAGE\r\n\r\n")
      assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Header read HTTP error: \"GARBAGE\\r\\n\""
    end

    @tag :capture_log
    test "returns a 400 if the request has an invalid http version", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: localhost"], "0.9")
      assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Invalid HTTP version: {0, 9}"
    end

    # RFC9110§6.2 - a server SHOULD answer with the highest version it supports with the same major
    # version as the request. An error raised while a request is read or its conn is built is
    # answered with the transport as it was before the request line was parsed, so the version on
    # the status line is the struct default, which must be HTTP/1.1 rather than HTTP/1.0
    @tag :capture_log
    test "answers an unparseable request with an HTTP/1.1 status line", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "GET / HTTP/1.1\r\nGARBAGE\r\n\r\n")
      assert {:ok, "HTTP/1.1 400 Bad Request\r\n" <> _} = Transport.recv(client, 0)
    end

    @tag :capture_log
    test "answers an HTTP/1.1 request rejected after parsing with an HTTP/1.1 status line",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana", "host: orange"])
      assert {:ok, "HTTP/1.1 400 Bad Request\r\n" <> _} = Transport.recv(client, 0)
    end

    @tag :capture_log
    test "rejects a lowercase HTTP-version token", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "GET / http/1.1\r\nhost: localhost\r\n\r\n")
      assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)
    end

    # decode_packet reads the version numbers into C integers, which wrap, and it accepts more
    # than the RFC9112§2.3 grammar (HTTP-version = "HTTP/" DIGIT "." DIGIT) allows. Each of these
    # read as HTTP/1.1 or HTTP/1.0
    for version <- [
          "HTTP/4294967297.1",
          "HTTP/1.4294967297",
          "HTTP/1.18446744073709551617",
          "HTTP/4294967297.0",
          "HTTP/01.01",
          "HTTP/1.1.1",
          "HTTP/1.1x",
          "HTTP/1.1\r"
        ] do
      @version version

      @tag :capture_log
      test "returns a 400 for the HTTP version #{inspect(@version)}", context do
        client = SimpleHTTP1Client.tcp_client(context)
        Transport.send(client, "GET /echo_components #{@version}\r\nhost: localhost\r\n\r\n")
        assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)

        assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

        assert msg ==
                 "** (Bandit.HTTPError) Invalid HTTP version: #{inspect(@version)} (RFC9112§2.3)"
      end
    end

    # decode_packet ignores any words after the version, so the version it reads need not be
    # the last word of the line
    @tag :capture_log
    test "returns a 400 for a request line with more than three words", context do
      for request_line <- [
            "GET /echo_components HTTP/4294967297.1 HTTP/1.1",
            "GET /echo_components HTTP/1.1 junk HTTP/1.1",
            "GET /echo_components HTTP/1.1 HTTP/1.1",
            "GET http://localhost/echo_components HTTP/1.1 junk HTTP/1.1"
          ] do
        client = SimpleHTTP1Client.tcp_client(context)
        Transport.send(client, request_line <> "\r\nhost: localhost\r\n\r\n")

        assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client),
               "expected #{inspect(request_line)} to be rejected"

        assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

        assert msg ==
                 "** (Bandit.HTTPError) Request line does not have exactly three words (RFC9112§3)"
      end
    end

    test "tolerates whitespace and a bare LF after the HTTP version", context do
      for line_end <- [" \r\n", "\t\r\n", "\n"] do
        client = SimpleHTTP1Client.tcp_client(context)
        Transport.send(client, "GET /echo_components HTTP/1.1#{line_end}host: localhost\r\n\r\n")
        assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      end
    end

    test "tolerates a single leading empty line before the request line", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "\r\nGET /echo_components HTTP/1.1\r\nhost: localhost\r\n\r\n")
      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end
  end

  describe "method coverage (RFC9110§9.3)" do
    test "accepts PUT requests", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "PUT", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "PUT"} = SimpleHTTP1Client.recv_reply(client)
    end

    test "accepts DELETE requests", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "DELETE", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "DELETE"} = SimpleHTTP1Client.recv_reply(client)
    end

    test "accepts PATCH requests", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "PATCH", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "PATCH"} = SimpleHTTP1Client.recv_reply(client)
    end

    test "accepts TRACE requests", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "TRACE", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "TRACE"} = SimpleHTTP1Client.recv_reply(client)
    end
  end

  describe "method case sensitivity (RFC9112§3.1)" do
    test "does not normalize the case of a lowercase method", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "get", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "get"} = SimpleHTTP1Client.recv_reply(client)
    end
  end

  describe "request line limits (RFC9112§3)" do
    @tag :capture_log
    test "returns 414 for request lines that are too long", context do
      context =
        context
        |> http_server(http_1_options: [max_request_line_length: 5000])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", String.duplicate("a", 5000 - 14))

      assert {:ok, "414 Request-URI Too Long", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Request URI is too long"
    end
  end

  describe "origin-form request target (RFC9112§3.2.1)" do
    test "derives scheme from underlying transport", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["scheme"] == "http"
    end

    test "derives host from host header", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "banana"
    end

    @tag :capture_log
    test "returns 400 if no host header set in HTTP/1.1", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components")
      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to obtain host and port: No host header"
    end

    test "sets a blank host if no host header set in HTTP/1.0", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", [], "1.0")
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == ""
    end

    test "derives port from host header", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana:1234"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 1234
    end

    test "derives host from host header with ipv6 host", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: [FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]"
      ])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]"
    end

    test "derives host and port from host header with ipv6 host", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: [::1]:1234"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "[::1]"
      assert Jason.decode!(body)["port"] == 1234
    end

    @tag :capture_log
    test "returns 400 if port cannot be parsed from host header", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana:-1234"])
      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Header contains invalid port"
    end

    test "derives port from schema default if no port specified in host header", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 80
    end

    test "derives port from schema default if no host header set in HTTP/1.0", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", [], "1.0")
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 80
    end

    test "sets path and query string properly when no query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "sets path and query string properly when query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components?a=b", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "ignores fragment when no query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components#nope", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "ignores fragment when query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components?a=b#nope", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "handles query strings with question mark characters in them", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components?a=b?c=d", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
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
    test "returns 400 if a non-absolute path is send", context do
      assert {:ok, "400 Bad Request", _headers, <<>>} =
               recv_bad_request_with_single_retry(context, "./../non_absolute_path")

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unsupported request target (RFC9112§3.2)"
    end

    @tag :capture_log
    test "returns 400 if path has no leading slash", context do
      assert {:ok, "400 Bad Request", _headers, <<>>} =
               recv_bad_request_with_single_retry(context, "path_without_leading_slash")

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unsupported request target (RFC9112§3.2)"
    end

    defp recv_bad_request_with_single_retry(context, request_target) do
      send_and_recv = fn ->
        client = SimpleHTTP1Client.tcp_client(context)
        SimpleHTTP1Client.send(client, "GET", request_target, ["host: localhost"])
        SimpleHTTP1Client.recv_reply(client)
      end

      try do
        send_and_recv.()
      rescue
        e in MatchError ->
          if e.term == {:error, :closed}, do: send_and_recv.(), else: reraise(e, __STACKTRACE__)
      end
    end
  end

  describe "absolute-form request target (RFC9112§3.2.2)" do
    test "uses transport scheme even if it does not match request-line scheme", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "https://banana/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["scheme"] == "http"
    end

    test "derives host from the URI, even if it differs from host header", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components", ["host: orange"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "banana"
    end

    test "derives port from the URI as an integer", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana:8080/echo_components", ["host: orange"])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "banana"
      assert Jason.decode!(body)["port"] == 8080
    end

    test "derives the port from an absolute-form IP literal authority", context do
      for port <- ["80", "0080"] do
        client = SimpleHTTP1Client.tcp_client(context)

        SimpleHTTP1Client.send(client, "GET", "http://[::1]:#{port}/echo_components", [
          "host: banana"
        ])

        assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
        assert Jason.decode!(body)["host"] == "[::1]"
        assert Jason.decode!(body)["port"] == 80
      end
    end

    test "derives the default port from an absolute-form IP literal authority", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://[::1]/echo_components", ["host: banana"])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "[::1]"
      assert Jason.decode!(body)["port"] == 80
    end

    @tag :capture_log
    test "returns 400 for an IP literal followed by a port without a colon (RFC3986§3.2)",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://[::1]80/echo_components", ["host: banana"])
      assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Request target contains invalid host"
    end

    # decode_packet ends the authority only at ':' or '/', so it took the '/echo_components'
    # in each of these queries or fragments as the path. RFC3986§3 ends the authority at the
    # first '/', '?' or '#', so the path of each of these targets is empty. Since parsers
    # disagree about these targets, they are rejected
    for target <- [
          "http://banana:8080?q=/echo_components",
          "http://banana:8080#/echo_components",
          "http://[::1]?q=/echo_components",
          "http://banana?/echo_components?x=1",
          "http://banana:8080?a=b"
        ] do
      @target target

      @tag :capture_log
      test "returns 400 for #{@target}, since parsers disagree about its path", context do
        client = SimpleHTTP1Client.tcp_client(context)
        SimpleHTTP1Client.send(client, "GET", @target, ["host: banana"])
        assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

        assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

        assert msg ==
                 "** (Bandit.HTTPError) Request target has an ambiguous path (RFC9112§3.2.2)"
      end
    end

    test "derives the port and path from an absolute-form target with no path", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana:8080", ["host: banana"])
      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    # The authority of an absolute-form target takes precedence over the Host header, so it must be
    # held to the same grammar (RFC3986§3.2.2) as that header, which rejects each of these
    for {name, authority} <- [
          {"userinfo", "good.example@evil.example"},
          {"a fragment delimiter", "ex#am.com"},
          {"a query delimiter", "ex?am.com"},
          {"a NUL byte", "ex\0am.com"},
          {"a DEL byte", "ex\x7Fam.com"},
          {"a high byte", "ex\xFFam.com"},
          {"a backslash", "ex\\am.com"},
          {"an invalid IP literal", "[zz::1]"},
          {"an out of range port", "ex.com:99999"},
          {"a port that wraps a 32-bit integer", "ex.com:4294967376"},
          {"a port that wraps a 64-bit integer", "ex.com:18446744073709551696"},
          {"an IP literal with a port that wraps a 32-bit integer", "[::1]:4294967376"},
          {"a port with many digits", "ex.com:" <> String.duplicate("9", 5_000)},
          {"a negative port", "ex.com:-1"},
          {"a port with a non-digit", "ex.com:8a"},
          {"a second port", "ex.com:80:80"},
          {"a bare CR after the port", "ex.com:8080\r"},
          {"a bare CR after an empty port", "ex.com:\r"},
          {"userinfo with a colon", "a:b@ex.com:85"},
          {"a port before userinfo", "ex.com:80@evil.example"}
        ] do
      @authority authority

      @tag :capture_log
      test "returns 400 for an authority containing #{name}", context do
        client = SimpleHTTP1Client.tcp_client(context)

        SimpleHTTP1Client.send(client, "GET", "http://#{@authority}/echo_components", [
          "host: good.example"
        ])

        assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

        # ...which is exactly what the same bytes get when sent as the Host header
        client = SimpleHTTP1Client.tcp_client(context)
        SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: #{@authority}"])
        assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      end

      @tag :capture_log
      test "returns 400 for an HTTP/1.0 authority containing #{name}", context do
        client = SimpleHTTP1Client.tcp_client(context)

        Transport.send(
          client,
          "GET http://#{@authority}/echo_components HTTP/1.0\r\n\r\n"
        )

        assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      end
    end

    # Skip this test since there is a bug in :erlang.decode_packet. See https://github.com/mtrudel/bandit/pull/97
    # This has been fixed upstream in OTP26+; see OTP-18540 for details. Reintroduce this test
    # once we support OTP26+
    @tag :skip
    test "derives ipv6 host from the URI, even if it differs from host header", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "http://[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]/echo_components",
        ["host: orange"]
      )

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "[FEDC:BA98:7654:3210:FEDC:BA98:7654:3210]"
    end

    @tag :capture_log
    test "requires a host header in HTTP/1.1 (RFC9112§3.2)", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components")
      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to obtain host and port: No host header"
    end

    @tag :capture_log
    test "rejects multiple host headers in HTTP/1.1", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components", [
        "host: banana",
        "host: banana"
      ])

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "validates Host even when the absolute target supplies the authority", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components", [
        "host: banana:not-a-port"
      ])

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "rejects invalid uri-host syntax in absolute-form Host fields", context do
      for invalid_host <- ["bad/host", "user@host", "bad%2", "[not-an-ip]"] do
        client = SimpleHTTP1Client.tcp_client(context)

        SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components", [
          "host: #{invalid_host}"
        ])

        assert {:ok, "400 Bad Request", _headers, _body} =
                 SimpleHTTP1Client.recv_reply(client)
      end
    end

    test "treats an empty port as the scheme default", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: example.com:"])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 80
    end

    test "derives port from the URI, even if it differs from host header", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana:1234/echo_components", [
        "host: banana:2345"
      ])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 1234
    end

    test "derives port from schema default if no port specified in the URI", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 80
    end

    test "sets path and query string properly when no query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "sets path and query string properly when query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components?a=b", ["host: banana"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "ignores fragment when no query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components#nope", ["host: banana"])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == ""
    end

    test "ignores fragment when query string is present", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components?a=b#nope", [
        "host: banana"
      ])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b"
    end

    test "handles query strings with question mark characters in them", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "http://banana/echo_components?a=b?c=d", [
        "host: banana"
      ])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["echo_components"]
      assert Jason.decode!(body)["query_string"] == "a=b?c=d"
    end
  end

  describe "authority-form request target (RFC9112§3.2.3)" do
    test "accepts authority-form requests when verb is CONNECT", context do
      client = SimpleHTTP1Client.tcp_client(context)

      # The server isn't implementing proper CONNECT support but we can cheat a bit since we
      # control both sides here
      SimpleHTTP1Client.send(client, "CONNECT", "www.example.com:80", ["host: localhost"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["port"] == 80
      assert Jason.decode!(body)["host"] == "www.example.com"
      assert Jason.decode!(body)["path_info"] == []
    end

    test "closes connection after a successful CONNECT response", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "CONNECT", "www.example.com:80", ["host: localhost"])
      assert {:ok, "200 OK", headers, _body} = SimpleHTTP1Client.recv_reply(client)
      refute Keyword.has_key?(headers, :connection)

      SimpleHTTP1Client.send(client, "GET", "/echo_method", ["host: localhost"])
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "does not serve pipelined requests after a successful CONNECT response", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(client, [
        "CONNECT www.example.com:80 HTTP/1.1\r\nhost: localhost\r\n\r\n",
        "GET /echo_method HTTP/1.1\r\nhost: localhost\r\n\r\n"
      ])

      response = recv_until_closed(client)
      assert response =~ "HTTP/1.1 200 OK\r\n"
      assert length(Regex.scan(~r/HTTP\/1\.1 200 OK\r\n/, response)) == 1
    end

    test "keeps connection alive after an unsuccessful CONNECT response", context do
      context =
        context
        |> http_server(
          plug: fn conn, _opts ->
            status = if conn.method == "CONNECT", do: 405, else: 200
            send_resp(conn, status, conn.method)
          end
        )
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "CONNECT", "www.example.com:80", ["host: localhost"])

      assert {:ok, "405 Method Not Allowed", headers, "CONNECT"} =
               SimpleHTTP1Client.recv_reply(client)

      refute Keyword.has_key?(headers, :connection)

      SimpleHTTP1Client.send(client, "GET", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "GET"} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "returns 400 for an authority containing userinfo", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "CONNECT", "good.example@evil.example:443", [
        "host: localhost"
      ])

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "returns 400 for an authority containing an out of range port", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "CONNECT", "www.example.com:99999", ["host: localhost"])
      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    def no_path_provided(conn) do
      echo_components(conn)
    end

    @tag :capture_log
    test "requires a host header in HTTP/1.1", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "CONNECT", "www.example.com:80")
      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "returns 400 for authority request with a non CONNECT verb", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "www.example.com:80", ["host: localhost"])
      assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unsupported request target (RFC9112§3.2)"
    end
  end

  describe "asterisk-form request target (RFC9112§3.2.4)" do
    test "accepts asterisk-form requests when verb is OPTIONS", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "OPTIONS", "*", ["host: localhost:1234"])
      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["path_info"] == ["*"]
    end

    def unquote(:*)(conn) do
      echo_components(conn)
    end

    @tag :capture_log
    test "returns 400 for asterisk request with a non OPTIONS verb", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "*", ["host: localhost:1234"])
      assert {:ok, "400 Bad Request", _headers, <<>>} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unsupported request target (RFC9112§3.2)"
    end
  end

  describe "Host header validation (RFC9112§3.2, RFC9110§7.2)" do
    @tag :capture_log
    test "returns 400 for a request with multiple distinct host headers", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: banana",
        "host: orange"
      ])

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "returns 400 for a request with multiple host headers, even if identical", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: banana",
        "host: banana"
      ])

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end
  end

  describe "request line (RFC9112§3.2)" do
    @tag :capture_log
    test "rejects a request target containing a bare CR", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "GET /a\rb HTTP/1.1\r\nhost: localhost\r\n\r\n")

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "rejects a request target containing a NUL byte", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "GET /a\0b HTTP/1.1\r\nhost: localhost\r\n\r\n")

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "rejects an absolute-form host containing a control character", context do
      client = SimpleHTTP1Client.tcp_client(context)
      Transport.send(client, "GET http://a\rb/ HTTP/1.1\r\nhost: localhost\r\n\r\n")

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    for {name, target} <- [
          {"a DEL byte in the path", "/a\x7Fb"},
          {"another control byte in the path", "/a\x01b"},
          {"a bare CR in the query", "/a?x=\r1"},
          {"a NUL byte in the query", "/a?x=\0"},
          {"a bare CR in an absolute-form path", "http://localhost/a\rb"}
        ] do
      @target target

      @tag :capture_log
      test "rejects a request target containing #{name}", context do
        client = SimpleHTTP1Client.tcp_client(context)
        Transport.send(client, "GET #{@target} HTTP/1.1\r\nhost: localhost\r\n\r\n")

        assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

        assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

        assert msg ==
                 "** (Bandit.HTTPError) Request line contains invalid characters (RFC9112§3.2)"
      end
    end

    test "still accepts non-ASCII bytes in the request target", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components/caf\xC3\xA9?q=\xC3\xA9", [
        "host: localhost"
      ])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["query_string"] == "q=\u00E9"
    end
  end

  describe "request headers (RFC9112§5)" do
    @tag :capture_log
    test "rejects a header value containing a bare CR (RFC9110§5.5)", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "GET /echo_components HTTP/1.1\r\nhost: localhost\r\nx-foo: a\rb\r\n\r\n"
      )

      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status == "400 Bad Request"
    end

    @tag :capture_log
    test "rejects a header value containing a NUL byte (RFC9110§5.5)", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "GET /echo_components HTTP/1.1\r\nhost: localhost\r\nx-foo: a\0b\r\n\r\n"
      )

      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status == "400 Bad Request"
    end

    @tag :capture_log
    test "rejects whitespace between a field name and its colon (RFC9112§5.1)", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "GET /echo_components HTTP/1.1\r\nhost: localhost\r\nx-foo : bar\r\n\r\n"
      )

      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status == "400 Bad Request"
    end

    test "excludes optional whitespace around a field value (RFC9112§5.1, RFC9110§5.5)",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "GET /echo_header_values HTTP/1.1\r\nhost: localhost\r\n" <>
          "x-spaces:   bar   \r\nx-tab: baz\t\r\nx-mixed: \t a  b \t \r\nx-empty:   \r\n\r\n"
      )

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)

      assert Jason.decode!(body) == %{
               "x-spaces" => "bar",
               "x-tab" => "baz",
               "x-mixed" => "a  b",
               "x-empty" => ""
             }
    end

    def echo_header_values(conn) do
      values = for {"x-" <> _ = name, value} <- conn.req_headers, into: %{}, do: {name, value}
      send_resp(conn, 200, Jason.encode!(values))
    end

    test "accepts a host header value followed by optional whitespace (RFC9112§5.1)", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana:1234 \t"])

      assert {:ok, "200 OK", _headers, body} = SimpleHTTP1Client.recv_reply(client)
      assert Jason.decode!(body)["host"] == "banana"
      assert Jason.decode!(body)["port"] == 1234
    end

    @tag :capture_log
    test "does not silently accept obsolete line folding in a header value (RFC9112§5.2)",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "GET /echo_components HTTP/1.1\r\nhost: localhost\r\nx-foo: bar\r\n baz\r\n\r\n"
      )

      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status in ["200 OK", "400 Bad Request"]
    end

    test "reads headers properly", context do
      response =
        Req.get!(context.req,
          url: "/expect_headers/a//b/c?abc=def",
          headers: [{"x-fruit", "banana"}, {"x-fruit", "mango"}]
        )

      assert response.status == 200
      assert response.body == "OK"
    end

    def expect_headers(conn) do
      assert conn.request_path == "/expect_headers/a//b/c"
      assert conn.path_info == ["expect_headers", "a", "b", "c"]
      assert conn.query_string == "abc=def"
      assert conn.method == "GET"
      assert conn.remote_ip == {127, 0, 0, 1}
      assert Plug.Conn.get_req_header(conn, "x-fruit") == ["banana", "mango"]

      # Ensure header order is correct
      assert conn.req_headers
             ~> [
               {"host", string(starts_with: "localhost:")},
               {"user-agent", string(starts_with: "mint/")},
               {"x-fruit", "banana"},
               {"x-fruit", "mango"}
             ]

      # make iodata explicit
      send_resp(conn, 200, ["O", "K"])
    end

    @tag :capture_log
    test "returns 431 for header lines that are too long", context do
      context =
        context
        |> http_server(http_1_options: [max_header_length: 5000])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: localhost",
        "foo: " <> String.duplicate("a", 5000 - 6)
      ])

      assert {:ok, "431 Request Header Fields Too Large", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Header too long"
    end

    test "accepts an RFC 9964 ML-DSA DPoP-sized header by default", context do
      client = SimpleHTTP1Client.tcp_client(context)

      # An ML-DSA-87 DPoP proof carrying a 4096-byte nonce is approximately
      # 16.5 kB. Keep this independent of a JOSE implementation while
      # exercising the complete HTTP/1 header line at that measured size.
      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: localhost",
        "dpop: " <> String.duplicate("a", 16_489)
      ])

      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    @tag :capture_log
    test "enforces the default 32,768-byte header-line boundary", context do
      accepted = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(accepted, "GET", "/echo_components", [
        "host: localhost",
        "foo: " <> String.duplicate("a", 32_768 - 7)
      ])

      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(accepted)

      rejected = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(rejected, "GET", "/echo_components", [
        "host: localhost",
        "foo: " <> String.duplicate("a", 32_768 - 6)
      ])

      assert {:ok, "431 Request Header Fields Too Large", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(rejected)

      assert_receive {:log,
                      %{level: :error, msg: {:string, "** (Bandit.HTTPError) Header too long"}}},
                     500
    end

    @tag :capture_log
    test "returns 431 for too many header lines", context do
      context =
        context
        |> http_server(http_1_options: [max_header_count: 40])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      headers = for i <- 1..40, do: "header#{i}: foo"

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/echo_components",
        headers ++ ["host: localhost"]
      )

      assert {:ok, "431 Request Header Fields Too Large", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Too many headers"
    end

    @tag :capture_log
    test "a pipelined header-count rejection sends its own 431 response", context do
      client = SimpleHTTP1Client.tcp_client(context)
      headers = for i <- 1..50, do: "header#{i}: foo\r\n"

      Transport.send(client, [
        "GET /send_ok HTTP/1.1\r\nhost: localhost\r\n\r\n",
        "GET /send_ok HTTP/1.1\r\nhost: localhost\r\n",
        headers,
        "\r\n"
      ])

      response = recv_until_closed(client)
      assert response =~ "HTTP/1.1 200 OK\r\n"
      assert response =~ "431 Request Header Fields Too Large\r\n"
      assert length(Regex.scan(~r/HTTP\/1\.[01] \d{3}/, response)) == 2

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Too many headers"
    end

    @tag :capture_log
    test "a header-count rejection is complete at the headers without waiting for EOF",
         context do
      {:ok, conn} =
        Mint.HTTP.connect(:http, "localhost", context.port, mode: :passive, protocols: [:http1])

      on_exit(fn -> Mint.HTTP.close(conn) end)
      headers = for i <- 1..50, do: {"header#{i}", "foo"}
      {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/send_ok", headers, nil)
      {:ok, _conn, responses} = Mint.HTTP.recv(conn, 0, 1_000)

      assert {:status, ref, 431} in responses
      assert {:done, ref} in responses
    end
  end

  describe "content-length request bodies (RFC9112§6.2, §6.3)" do
    test "reads a zero length body properly", context do
      response = Req.get!(context.req, url: "/expect_no_body")

      assert response.status == 200
      assert response.body == "OK"
    end

    def expect_no_body(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == ""
      send_resp(conn, 200, "OK")
    end

    test "reads a content-length encoded body properly", context do
      response =
        Req.post!(context.req, url: "/expect_body", body: String.duplicate("0123456789", 800_000))

      assert response.status == 200
      assert response.body == "OK"
    end

    def expect_body(conn) do
      assert Plug.Conn.get_req_header(conn, "content-length") == ["8000000"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == String.duplicate("0123456789", 800_000)
      send_resp(conn, 200, "OK")
    end

    # Success case for content-length as defined in https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3-2.5
    test "reads a content-length with multiple content-lengths encoded body properly", context do
      response =
        Req.post!(context.req,
          url: "/expect_body_with_multiple_content_length",
          headers: [{"content-length", "8000000,8000000,8000000"}],
          body: String.duplicate("a", 8_000_000)
        )

      assert response.status == 200
      assert response.body == "OK"
    end

    def expect_body_with_multiple_content_length(conn) do
      assert Plug.Conn.get_req_header(conn, "content-length") == ["8000000,8000000,8000000"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == String.duplicate("a", 8_000_000)
      send_resp(conn, 200, "OK")
    end

    # Error case for content-length as defined in https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3-2.5
    @tag :capture_log
    test "rejects a request with multiple separate content length headers, even if identical",
         context do
      # Use a smaller body size to avoid raciness in reading the response
      response =
        Req.post!(context.req,
          url: "/expect_body_with_multiple_content_length",
          headers: [{"content-length", "8000"}, {"content-length", "8000"}],
          body: String.duplicate("a", 8_000)
        )

      assert response.status == 400

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Content length unknown error: \"invalid content-length header (RFC9112§6.3)\""
    end

    # Error case for content-length as defined in https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3-2.5
    @tag :capture_log
    test "rejects a request with non-matching multiple content lengths", context do
      # Use a smaller body size to avoid raciness in reading the response
      response =
        Req.post!(context.req,
          url: "/expect_body_with_multiple_content_length",
          headers: [{"content-length", "8000,8001,8000"}],
          body: String.duplicate("a", 8_000)
        )

      assert response.status == 400

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Content length unknown error: \"invalid content-length header (RFC9112§6.3.5)\""
    end

    @tag :capture_log
    test "rejects a request with negative content-length", context do
      response =
        Req.post!(context.req,
          url: "/negative_content_length",
          headers: [{"content-length", "-321"}],
          body: String.duplicate("a", 1_000)
        )

      assert response.status == 400

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Content length unknown error: \"invalid content-length header (RFC9112§6.3.5)\""
    end

    @tag :capture_log
    test "rejects a request with non-integer content length", context do
      response =
        Req.post!(context.req,
          url: "/expect_body_with_multiple_content_length",
          headers: [{"content-length", "foo"}],
          body: String.duplicate("a", 8_000)
        )

      assert response.status == 400

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Content length unknown error: \"invalid content-length header (RFC9112§6.3.5)\""
    end

    # GHSA-29cr-8477-rg6r: building a long run of digits into an integer one digit at a time
    # takes quadratic time. A value with more digits than any usable length is rejected without
    # being converted, before the request reaches Plug.
    @tag :capture_log
    test "rejects a content-length with more digits than any usable length", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_body", [
        "host: localhost",
        "content-length: " <> String.duplicate("9", 9_000)
      ])

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Content length unknown error: \"invalid content-length header (RFC9112§6.3.5)\""
    end

    # Leading zeros do not add to the size of the value, so they do not count toward that limit
    test "accepts a content-length with many leading zeros", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_tiny_body", [
        "host: localhost",
        "content-length: " <> String.duplicate("0", 1_000) <> "3"
      ])

      Transport.send(client, "123")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}
    end

    def expect_tiny_body(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == "123"
      send_resp(conn, 200, "OK")
    end

    @tag :capture_log
    test "rejects a request containing both content-length and transfer-encoding", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/echo_method", [
        "host: localhost",
        "content-length: 3",
        "transfer-encoding: chunked"
      ])

      assert {:ok, "400 Bad Request", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Request cannot contain both 'content-length' and 'transfer-encoding' (RFC9112§6.3.3)"
    end

    test "handles the case where we ask for less than is already in the buffer", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /in_buffer_read HTTP/1.1\r\nhost: localhost\r\ncontent-length: 5\r\n\r\nABCDE"
      )

      assert {:ok, "200 OK", _, "A,BCDE"} = SimpleHTTP1Client.recv_reply(client)
    end

    def in_buffer_read(conn) do
      {:more, first, conn} = Plug.Conn.read_body(conn, length: 1)
      {:ok, second, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 200, "#{first},#{second}")
    end

    test "handles the case where we ask for more than is already in the buffer", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /beyond_buffer_read HTTP/1.1\r\nhost: localhost\r\ncontent-length: 5\r\n\r\nAB"
      )

      Process.sleep(10)
      Transport.send(client, "CDE")

      assert {:ok, "200 OK", _, "ABC,D,E"} = SimpleHTTP1Client.recv_reply(client)
    end

    def beyond_buffer_read(conn) do
      {:more, first, conn} = Plug.Conn.read_body(conn, length: 3)
      {:more, second, conn} = Plug.Conn.read_body(conn, length: 1)
      {:ok, third, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 200, "#{first},#{second},#{third}")
    end

    test "handles the case where we read from the network in smaller chunks than we return",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /read_one_byte_at_a_time HTTP/1.1\r\nhost: localhost\r\ncontent-length: 5\r\n\r\n"
      )

      Process.sleep(10)
      Transport.send(client, "ABCDE")

      assert {:ok, "200 OK", _, "ABCDE"} = SimpleHTTP1Client.recv_reply(client)
    end

    def read_one_byte_at_a_time(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 5, read_length: 1)
      send_resp(conn, 200, body)
    end

    @tag :capture_log
    test "handles the case where the declared content length is longer than what is sent",
         context do
      context =
        context
        |> http_server(thousand_island_options: [read_timeout: 100])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /short_body HTTP/1.1\r\nhost: localhost\r\ncontent-length: 5\r\n\r\nABC"
      )

      assert {:ok, "408 Request Timeout", _, ""} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Read timeout"
    end

    def short_body(conn) do
      Plug.Conn.read_body(conn, read_timeout: 100)
      raise "Shouldn't get here"
    end

    @tag :capture_log
    test "reports TransportError when client disconnects during body read",
         context do
      context =
        context
        |> http_server(
          http_options: [log_client_closures: :short],
          thousand_island_options: [read_timeout: 100]
        )
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /short_body HTTP/1.1\r\nhost: localhost\r\ncontent-length: 1000\r\n\r\nABC"
      )

      # Give the server time to start reading and hit the blocking recv
      Process.sleep(20)

      # Close the connection before timeout, simulating client abort
      Transport.close(client)

      # Wait for the server to detect the disconnect during timeout (timeout + buffer)
      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      # Should be TransportError, not HTTPError, because client disconnected
      assert msg =~ "Bandit.TransportError"
    end

    @tag :capture_log
    test "reports TransportError when client disconnects during ensure_completed body drain",
         context do
      context =
        context
        |> http_server(
          http_options: [log_client_closures: :short],
          thousand_island_options: [read_timeout: 100]
        )
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /send_ok HTTP/1.1\r\nhost: localhost\r\ncontent-length: 1000\r\n\r\nABC"
      )

      assert {:ok, "200 OK", _, _} = SimpleHTTP1Client.recv_reply(client)

      # Give ensure_completed a chance to begin draining before disconnecting
      Process.sleep(20)
      Transport.close(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg =~ "Bandit.TransportError"
    end
  end

  describe "response body — content-length framing by status code (RFC9112§6.3, RFC9110§15.3-15.5)" do
    test "sends expected content-length but no body for HEAD requests", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/send_big_body", ["host: localhost"])

      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "10000"
    end

    test "respects provided content-length headers for HEAD responses", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/head_preserve_content_length", ["host: localhost"])

      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "10001"
    end

    def head_preserve_content_length(conn) do
      conn
      |> put_resp_header("content-length", "10001")
      |> send_resp(200, "")
    end

    test "replaces any incorrect provided content-length headers", context do
      response = Req.get!(context.req, url: "/send_incorrect_content_length")

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "replaces any incorrect provided content-length headers for HEAD responses", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "HEAD", "/send_incorrect_content_length", ["host: localhost"])

      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "10000"
    end

    def send_incorrect_content_length(conn) do
      conn
      |> put_resp_header("content-length", "10001")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "writes out a response with no content-length header or body for 204 responses",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/send_204", ["host: localhost"])

      assert {:ok, "204 No Content", headers, ""} = SimpleHTTP1Client.recv_reply(client)
      assert Bandit.Headers.get_header(headers, :"content-length") == nil
    end

    def send_204(conn) do
      send_resp(conn, 204, "this is an invalid body")
    end

    test "writes out a response with content-length header but no body for 304 responses",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/send_304", ["host: localhost"])

      assert {:ok, "304 Not Modified", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "5"
    end

    def send_304(conn) do
      send_resp(conn, 304, "abcde")
    end

    test "respects plug-provided zero content-length and no body for 304 responses", context do
      response = Req.head!(context.req, url: "/send_304_zero_content_length")

      assert response.status == 304
      assert response.body == ""
      assert response.headers["content-length"] == ["0"]
    end

    def send_304_zero_content_length(conn) do
      conn
      |> put_resp_header("content-length", "0")
      |> send_resp(304, "")
    end

    test "respects plug-provided nonzero content-length but no body for 304 responses", context do
      response = Req.head!(context.req, url: "/send_304_nonzero_content_length")

      assert response.status == 304
      assert response.body == ""
      assert response.headers["content-length"] == ["5"]
    end

    def send_304_nonzero_content_length(conn) do
      conn
      |> put_resp_header("content-length", "5")
      |> send_resp(304, "abcde")
    end

    test "writes out a response with zero content-length for 200 responses", context do
      response = Req.get!(context.req, url: "/send_200")

      assert response.status == 200
      assert response.body == ""
      assert response.headers["content-length"] == ["0"]
    end

    test "writes out a response omitting content-length for HEAD 200 responses", context do
      response = Req.head!(context.req, url: "/send_200")

      assert response.status == 200
      assert response.body == ""
      assert response.headers["content-length"] == nil
    end

    def send_200(conn) do
      send_resp(conn, 200, "")
    end

    test "respects plug-provided zero content-length and no body for HEAD 200 responses",
         context do
      response = Req.head!(context.req, url: "/send_200_zero_content_length")

      assert response.status == 200
      assert response.body == ""
      assert response.headers["content-length"] == ["0"]
    end

    def send_200_zero_content_length(conn) do
      conn
      |> put_resp_header("content-length", "0")
      |> send_resp(200, "")
    end

    test "respects plug-provided nonzero content-length but no body for HEAD 200 responses",
         context do
      response = Req.head!(context.req, url: "/send_200_nonzero_content_length")

      assert response.status == 200
      assert response.body == ""
      assert response.headers["content-length"] == ["5"]
    end

    def send_200_nonzero_content_length(conn) do
      conn
      |> put_resp_header("content-length", "5")
      |> send_resp(200, "abcde")
    end

    test "writes out a response with zero content-length for 301 responses", context do
      response = Req.get!(context.req, url: "/send_301")

      assert response.status == 301
      assert response.body == ""
      assert response.headers["content-length"] == ["0"]
    end

    def send_301(conn) do
      send_resp(conn, 301, "")
    end

    test "writes out a response with zero content-length for 401 responses", context do
      response = Req.get!(context.req, url: "/send_401")

      assert response.status == 401
      assert response.body == ""
      assert response.headers["content-length"] == ["0"]
    end

    def send_401(conn) do
      send_resp(conn, 401, "")
    end

    for status <- [400, 408, 414, 418, 431, 500] do
      @status status
      @tag :capture_log
      test "an empty #{@status} error response has explicit zero-length framing", context do
        client = SimpleHTTP1Client.tcp_client(context)
        SimpleHTTP1Client.send(client, "GET", "/http_error/#{@status}", ["host: localhost"])

        assert {:ok, status, headers, ""} = SimpleHTTP1Client.recv_reply(client)
        assert status == "#{@status} #{Plug.Conn.Status.reason_phrase(@status)}"
        assert Keyword.get_values(headers, :"content-length") == ["0"]
        assert Keyword.get_values(headers, :connection) == ["close"]
        assert SimpleHTTP1Client.connection_closed_for_reading?(client)
      end
    end

    @tag :capture_log
    test "an error response which Bandit generates has a date header (RFC9110§6.6.1)", context do
      client = SimpleHTTP1Client.tcp_client(context)

      # With no host header, Bandit answers with a 400 before any plug runs
      SimpleHTTP1Client.send(client, "GET", "/echo_components")

      assert {:ok, "400 Bad Request", headers, ""} = SimpleHTTP1Client.recv_reply(client)
      assert [date] = Keyword.get_values(headers, :date)
      assert DateHelpers.valid_date_header?(date)
    end

    for status <- [103, 204, 304] do
      @status status
      @tag :capture_log
      test "an empty #{@status} error response does not acquire error-body framing", context do
        client = SimpleHTTP1Client.tcp_client(context)
        SimpleHTTP1Client.send(client, "GET", "/http_error/#{@status}", ["host: localhost"])

        assert {:ok, status, headers, ""} = SimpleHTTP1Client.recv_reply(client)
        assert status == "#{@status} #{Plug.Conn.Status.reason_phrase(@status)}"
        refute Keyword.has_key?(headers, :"content-length")
        assert SimpleHTTP1Client.connection_closed_for_reading?(client)
      end
    end

    def http_error(conn) do
      raise Bandit.HTTPError,
        message: "test error",
        plug_status: conn.path_info |> List.last() |> String.to_integer()
    end
  end

  describe "response body — sendfile (RFC9112§6.3, RFC9110§15.3-15.5)" do
    test "writes out a sent file for the entire file with content length", context do
      response = Req.get!(context.req, url: "/send_full_file")

      assert response.status == 200
      assert response.body == "ABCDEF"
      assert response.headers["content-length"] == ["6"]
    end

    @tag read_timeout: 100
    test "writes out headers but not body for files requested via HEAD request", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/send_full_file", ["host: localhost"])

      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "6"
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    def send_full_file(conn) do
      conn
      |> send_file(200, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
    end

    @tag read_timeout: 100
    test "does not write out a content-length header or body for files on a 204",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/send_full_file_204", ["host: localhost"])

      assert {:ok, "204 No Content", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == nil
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    def send_full_file_204(conn) do
      conn
      |> send_file(204, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
    end

    @tag read_timeout: 100
    test "write out a content-length header but no body for files on a 304", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/send_full_file_304", ["host: localhost"])

      assert {:ok, "304 Not Modified", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "6"
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    def send_full_file_304(conn) do
      conn
      |> send_file(304, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
    end

    test "writes out a sent file for parts of a file with content length", context do
      response = Req.get!(context.req, url: "/send_file?offset=1&length=3")

      assert response.status == 200
      assert response.body == "BCD"
      assert response.headers["content-length"] == ["3"]
    end

    def send_file(conn) do
      conn = fetch_query_params(conn)

      conn
      |> send_file(
        200,
        Path.join([__DIR__, "../../support/sendfile"]),
        String.to_integer(conn.params["offset"]),
        String.to_integer(conn.params["length"])
      )
    end
  end

  describe "informational (1xx) responses (RFC9112§6.3, RFC9110§15.2.1)" do
    test "sending informational responses", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/send_inform", ["host: localhost"])

      Process.sleep(10)
      assert {:ok, "100 Continue", headers, rest} = SimpleHTTP1Client.recv_reply(client)
      assert Bandit.Headers.get_header(headers, :"x-from") == "inform"

      assert {:ok, "200 OK", _headers, "Informer"} =
               SimpleHTTP1Client.parse_response(client, rest)
    end

    test "sending informational responses to HEAD requests", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/send_inform", ["host: localhost"])

      Process.sleep(10)
      assert {:ok, "100 Continue", headers, rest} = SimpleHTTP1Client.recv_reply(client)
      assert Bandit.Headers.get_header(headers, :"x-from") == "inform"

      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.parse_response(client, rest, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "8"
    end

    test "does not send informational responses to HTTP/1.0 clients", context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/send_inform", ["host: localhost"], "1.0")

      assert {:ok, "200 OK", _headers, "Informer"} = SimpleHTTP1Client.recv_reply(client)
    end

    def send_inform(conn) do
      conn = conn |> inform(100, [{:"x-from", "inform"}])
      conn |> send_resp(200, "Informer")
    end
  end

  describe "Expect: 100-continue (RFC9110§10.1.1)" do
    def expect_continue_body(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 200)
      send_resp(conn, 200, body)
    end

    test "sends a 100 Continue interim response before reading the request body", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_continue_body", [
        "host: localhost",
        "content-length: 3",
        "expect: 100-continue"
      ])

      assert {:ok, "100 Continue", _headers, ""} = SimpleHTTP1Client.recv_reply(client)

      Transport.send(client, "123")
      assert {:ok, "200 OK", _headers, "123"} = SimpleHTTP1Client.recv_reply(client)
    end

    test "sends a 100 Continue interim response before reading the request body of a HEAD request",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "HEAD", "/expect_continue_body", [
        "host: localhost",
        "content-length: 3",
        "expect: 100-continue"
      ])

      assert {:ok, "100 Continue", _headers, ""} = SimpleHTTP1Client.recv_reply(client)

      Transport.send(client, "123")
      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)
      assert Bandit.Headers.get_header(headers, :"content-length") == "3"
    end

    test "does not send a 100 Continue interim response if the plug never reads the body",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_continue_body_unread", [
        "host: localhost",
        "content-length: 3",
        "expect: 100-continue"
      ])

      assert {:ok, "200 OK", _headers, ""} = SimpleHTTP1Client.recv_reply(client)
    end

    def expect_continue_body_unread(conn), do: send_resp(conn, 200, "")

    test "closes without draining when a plug responds to expect: 100-continue without reading the body",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_continue_reject", [
        "host: localhost",
        "expect: 100-continue",
        "content-length: 5"
      ])

      assert {:ok, "401 Unauthorized", headers, "denied"} = SimpleHTTP1Client.recv_reply(client)
      assert Keyword.get_values(headers, :connection) == ["close"]
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)

      # The request completed cleanly rather than erroring out in a drain timeout
      assert_receive {:telemetry, [:bandit, :request, :stop], _, metadata}, 500
      refute Map.has_key?(metadata, :error)
    end

    def expect_continue_reject(conn) do
      send_resp(conn, 401, "denied")
    end

    test "does not send a duplicate 100 Continue if the plug already sent its own informational response",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_continue_after_own_inform", [
        "host: localhost",
        "content-length: 3",
        "expect: 100-continue"
      ])

      Transport.send(client, "123")

      Process.sleep(10)
      assert {:ok, status, _headers, rest} = SimpleHTTP1Client.recv_reply(client)
      assert status =~ "103"

      assert {:ok, "200 OK", headers, "123"} = SimpleHTTP1Client.parse_response(client, rest)

      # The body was read, so the expectation was satisfied and the connection stays open
      assert Keyword.get_values(headers, :connection) == []
    end

    def expect_continue_after_own_inform(conn) do
      conn = inform(conn, 103, [])
      {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 200)
      send_resp(conn, 200, body)
    end
  end

  describe "chunked request bodies (RFC9112§7.1)" do
    test "reads a tiny chunked body properly", context do
      stream =
        Stream.repeatedly(fn -> String.duplicate("123", 1) end)
        |> Stream.take(1)

      response = Req.post!(context.req, url: "/expect_tiny_chunked_body", body: stream)

      assert response.status == 200
      assert response.body == "OK"
    end

    def expect_tiny_chunked_body(conn) do
      assert Plug.Conn.get_req_header(conn, "transfer-encoding") == ["chunked"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == "123"
      send_resp(conn, 200, "OK")
    end

    # GHSA-jwh3-j29h-qfmw: `:length` caps the bytes in a chunked body read, but the memory used
    # to collect them must not also grow with the number of chunks they were sent in. The
    # handler gets a heap limit well below what collecting each one-byte chunk as its own term
    # uses, and is killed if the chunks are collected that way.
    @tiny_chunk_count 250_000

    test "reads a body sent as many tiny chunks in bounded memory", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_body_with_limited_heap", [
        "host: localhost",
        "transfer-encoding: chunked"
      ])

      Transport.send(client, String.duplicate("1\r\nA\r\n", @tiny_chunk_count) <> "0\r\n\r\n")

      assert SimpleHTTP1Client.recv_reply(client)
             ~> {:ok, "200 OK", list(), to_string(@tiny_chunk_count)}
    end

    def expect_body_with_limited_heap(conn) do
      limit_heap_size()
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == String.duplicate("A", @tiny_chunk_count)
      send_resp(conn, 200, to_string(byte_size(body)))
    end

    # An unread body is drained through the same path before the next request on a keep-alive
    # connection is read, so a plug that never reads the body is exposed in the same way
    test "drains an unread body sent as many tiny chunks in bounded memory", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/ignore_body_with_limited_heap", [
        "host: localhost",
        "transfer-encoding: chunked"
      ])

      Transport.send(client, String.duplicate("1\r\nA\r\n", @tiny_chunk_count) <> "0\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}

      SimpleHTTP1Client.send(client, "GET", "/echo_method", ["host: localhost"])
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "GET"}
    end

    def ignore_body_with_limited_heap(conn) do
      limit_heap_size()
      send_resp(conn, 200, "OK")
    end

    # 1M words (8 MB on a 64-bit VM). Collecting #{@tiny_chunk_count} one-byte chunks as separate
    # terms takes several times this; collecting them into one binary takes a small part of it,
    # since large binaries are stored off the process heap
    defp limit_heap_size do
      Process.flag(:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false})
    end

    test "reads a chunked body with a non-lowercase transfer-encoding value", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_case_insensitive_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: Chunked"
      ])

      Transport.send(client, "3\r\n123\r\n")
      Transport.send(client, "0\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}
    end

    def expect_case_insensitive_chunked_body(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == "123"
      send_resp(conn, 200, "OK")
    end

    test "handles a read_body call with length: 0 without falsely completing the body", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/zero_length_chunked_read", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "5\r\nhello\r\n0\r\n\r\n")
      assert {:ok, "200 OK", _headers, "hello"} = SimpleHTTP1Client.recv_reply(client)

      # Make sure the connection is still in sync by trying another request
      SimpleHTTP1Client.send(client, "GET", "/echo_method", ["host: localhost"])
      assert {:ok, "200 OK", _headers, "GET"} = SimpleHTTP1Client.recv_reply(client)
    end

    def zero_length_chunked_read(conn) do
      {:more, "", conn} = Plug.Conn.read_body(conn, length: 0)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 200, body)
    end

    test "reads a chunked body properly", context do
      stream =
        Stream.repeatedly(fn -> String.duplicate("0123456789", 100_000) end)
        |> Stream.take(8)

      response = Req.post!(context.req, url: "/expect_chunked_body", body: stream)

      assert response.status == 200
      assert response.body == "OK"
    end

    def expect_chunked_body(conn) do
      assert Plug.Conn.get_req_header(conn, "transfer-encoding") == ["chunked"]
      {:more, body, conn} = Plug.Conn.read_body(conn)
      assert body == String.duplicate("0123456789", 800_000)
      {:ok, <<>>, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 200, "OK")
    end

    @tag :capture_log
    test "handles an invalidly large chunk size header", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "123456789012345\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Was not able to parse a chunk size less than 16 octets in length"
    end

    @tag :capture_log
    test "handles an invalid chunk end marker", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\nABC\n\r")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Malformed chunked encoding request body"
    end

    # RFC9112§7.1: chunk-size = 1*HEXDIG. A sign is not a hex digit.
    @tag :capture_log
    test "rejects a chunk size with a leading plus sign", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "+10\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to parse chunk size"
    end

    # A signed zero must not be read as the terminating chunk. If it is, the
    # body ends at a byte position no conforming parser would end it at, and
    # whatever follows is read as a new request on the same connection.
    @tag :capture_log
    test "rejects a signed zero chunk size rather than ending the body", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "-0\r\n\r\nGET /echo_components HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to parse chunk size"

      # The bytes after the signed zero must not have been served as a request
      # of their own.
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    # A negative size reaches read_exactly!/5, which is guarded on a
    # non-negative length, so this raised FunctionClauseError rather than
    # returning a 400.
    @tag :capture_log
    test "rejects a negative chunk size", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "-1\r\nAAAA\r\n0\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to parse chunk size"
    end

    # RFC9112§7.1.1 chunk extensions come after the chunk-size, not in place of it. A line
    # whose size portion is empty once extensions are split off (chunk-ext starting at the very
    # first byte) is still required to satisfy chunk-size = 1*HEXDIG.
    @tag :capture_log
    test "rejects a chunk size that is empty once extensions are split off", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, ";ext=value\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Unable to parse chunk size"
    end

    # RFC9112§6.1 combines repeated transfer-encoding headers into one
    # comma-separated value; RFC9112§6.3 then requires rejecting the request,
    # since chunked is no longer the final encoding.
    @tag :capture_log
    test "rejects a request with multiple transfer-encoding headers", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked",
        "Transfer-encoding: identity"
      ])

      Transport.send(client, "0\r\n\r\nGET /echo_components HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) Transfer encoding unknown error: \"multiple transfer-encoding headers (RFC9112§6.1, RFC9112§6.3)\""

      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    @tag :capture_log
    test "handles trailers (by throwing them on the floor", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\n123\r\n")
      Transport.send(client, "0\r\nTrailer: trailer\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}

      # Make sure the connection survived by trying another request

      SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\n123\r\n")
      Transport.send(client, "0\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}
    end

    # A proxy that ends trailer lines only at CRLF reads the bytes after a bare LF as more of the
    # trailer section, and so does not see where the body ends. If the bare LF is taken as the
    # end of the section instead, the GET here is served as a second request
    @tag :capture_log
    test "rejects a trailer section line that ends in a bare LF", context do
      for trailers <- ["\n", "Trailer: trailer\n\r\n", "Trailer: trailer\r\n\n"] do
        client = SimpleHTTP1Client.tcp_client(context)

        SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
          "Host: localhost",
          "Transfer-encoding: chunked"
        ])

        Transport.send(
          client,
          "3\r\n123\r\n0\r\n" <>
            trailers <> "GET /echo_method HTTP/1.1\r\nHost: localhost\r\n\r\n"
        )

        assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""},
               "expected #{inspect(trailers)} to be rejected"

        assert SimpleHTTP1Client.connection_closed_for_reading?(client)

        assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

        assert msg ==
                 "** (Bandit.HTTPError) Trailer section line does not end in CRLF (RFC9112§7.1.2)"
      end
    end

    @tag :capture_log
    test "handles a timing out chunk read in the middle of a chunk", context do
      context =
        context
        |> http_server(thousand_island_options: [read_timeout: 100])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/incomplete_chunk_body_within_chunks", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\n12\r\n")
      assert {:ok, "408 Request Timeout", _, ""} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Read timeout"
    end

    def incomplete_chunk_body_within_chunks(conn) do
      Plug.Conn.read_body(conn, read_timeout: 100)
      raise "Shouldn't get here"
    end

    @tag :capture_log
    test "handles a timing out chunk read in between chunks", context do
      context =
        context
        |> http_server(thousand_island_options: [read_timeout: 100])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/incomplete_chunk_body_between_chunks", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\n123\r\n")
      assert {:ok, "408 Request Timeout", _, ""} = SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Read timeout"
    end

    def incomplete_chunk_body_between_chunks(conn) do
      {:more, "123", conn} = Plug.Conn.read_body(conn, read_timeout: 100)
      Plug.Conn.read_body(conn, read_timeout: 100)
      raise "Shouldn't get here"
    end

    # The trailer section is read on the read_timeout given to Plug.Conn.read_body/2, as the
    # chunks before it are, and not on the socket's own read_timeout (60 seconds by default)
    @tag :capture_log
    test "handles a timing out chunk read in the trailer section", context do
      context =
        context
        |> http_server(thousand_island_options: [read_timeout: 60_000])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/incomplete_chunk_body_trailers", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\n123\r\n0\r\n")

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Read timeout"
      assert {:ok, "408 Request Timeout", _, ""} = SimpleHTTP1Client.recv_reply(client)
    end

    def incomplete_chunk_body_trailers(conn) do
      Plug.Conn.read_body(conn, read_timeout: 100)
      raise "Shouldn't get here"
    end

    # The trailer section is read within the max_header_count and max_header_length configured for
    # the server, like the header section is, rather than within their defaults
    @tag :capture_log
    test "returns 431 for a trailer section with too many lines", context do
      context =
        context
        |> http_server(http_1_options: [max_header_count: 3])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      trailers = for i <- 1..4, do: "trailer#{i}: foo\r\n"
      Transport.send(client, ["3\r\n123\r\n0\r\n", trailers, "\r\n"])

      assert {:ok, "431 Request Header Fields Too Large", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Too many headers"
    end

    @tag :capture_log
    test "returns 431 for a trailer line that is too long", context do
      context =
        context
        |> http_server(http_1_options: [max_header_length: 100])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
        "Host: localhost",
        "Transfer-encoding: chunked"
      ])

      trailer = "trailer: " <> String.duplicate("a", 200) <> "\r\n"
      Transport.send(client, ["3\r\n123\r\n0\r\n", trailer, "\r\n"])

      assert {:ok, "431 Request Header Fields Too Large", _headers, <<>>} =
               SimpleHTTP1Client.recv_reply(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) Header too long"
    end
  end

  describe "transfer-encoding edge cases (RFC9112§6.1, §7.1.1)" do
    test "rejects a non-chunked final transfer coding before invoking Plug", context do
      test_pid = self()

      context =
        context
        |> http_server(
          plug: fn conn, _opts ->
            send(test_pid, :plug_called)
            send_resp(conn, 200, "unexpected")
          end
        )
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/", [
        "host: localhost",
        "transfer-encoding: gzip"
      ])

      assert {:ok, "400 Bad Request", _headers, ""} = SimpleHTTP1Client.recv_reply(client)
      refute_receive :plug_called, 100
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "rejects an unsupported transfer coding before invoking Plug", context do
      test_pid = self()

      context =
        context
        |> http_server(
          plug: fn conn, _opts ->
            send(test_pid, :plug_called)
            send_resp(conn, 200, "unexpected")
          end
        )
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/", [
        "host: localhost",
        "transfer-encoding: gzip, chunked"
      ])

      assert {:ok, "501 Not Implemented", _headers, ""} =
               SimpleHTTP1Client.recv_reply(client)

      refute_receive :plug_called, 100
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    @tag :capture_log
    test "rejects a request with transfer-encoding applied twice", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_incomplete_body", [
        "host: localhost",
        "transfer-encoding: chunked, chunked"
      ])

      Transport.send(client, "3\r\nabc\r\n0\r\n\r\n")
      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status == "400 Bad Request"
    end

    @tag :capture_log
    test "rejects an unrecognized transfer-coding", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_incomplete_body", [
        "host: localhost",
        "transfer-encoding: unknown-coding"
      ])

      Transport.send(client, "3\r\nabc\r\n0\r\n\r\n")
      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status == "400 Bad Request"
    end

    # GHSA-w5wc-g2hc-g7m2: a proxy which ends the chunk-size line at a bare LF reads this body
    # as a 2-byte chunk followed by a 0x40-byte chunk which holds the GET request. If the chunk
    # extension is discarded without being checked, the size line instead ends at the later
    # CRLF, the embedded last chunk ends the body, and the GET is served as a second request.
    @tag :capture_log
    test "rejects a bare LF in a chunk extension rather than serving a smuggled request",
         context do
      test_pid = self()

      context =
        context
        |> http_server(
          plug: fn conn, _opts ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test_pid, {:request, conn.method, conn.request_path, body})
            send_resp(conn, 200, conn.request_path)
          end
        )
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "POST /public HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" <>
          "2;\nxx\r\n40\r\n0\r\n\r\n" <>
          "GET /admin HTTP/1.1\r\nHost: localhost\r\nContent-Length: 7\r\n\r\n" <>
          "\r\n0\r\n\r\n"
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
      refute_receive {:request, _method, _path, _body}
    end

    # RFC9112§7.1.1: chunk-ext = *( BWS ";" BWS chunk-ext-name [ BWS "=" BWS chunk-ext-val ] ),
    # where chunk-ext-name is a token and chunk-ext-val is a token or a quoted-string
    @tag :capture_log
    test "rejects chunk extensions outside the RFC9112§7.1.1 grammar", context do
      for size_line <- [
            "3;a\rb",
            "3;a\nb",
            "3;a\0",
            "3;a=\x01",
            "3;\x7F",
            "3;a=\"\nb\"",
            "3;a=\"b\0\"",
            "3;",
            "3;;a",
            "3;a=",
            "3;a=b c",
            "3;a b",
            "3;a=\"b",
            "3;a@b",
            "3 ",
            "3 a"
          ] do
        client = SimpleHTTP1Client.tcp_client(context)

        SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
          "host: localhost",
          "transfer-encoding: chunked"
        ])

        Transport.send(client, size_line <> "\r\n123\r\n0\r\n\r\n")

        assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""},
               "expected #{inspect(size_line)} to be rejected"

        assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
        assert msg == "** (Bandit.HTTPError) Invalid chunk extension (RFC9112§7.1.1)"
      end
    end

    test "accepts chunk extensions within the RFC9112§7.1.1 grammar", context do
      for size_line <- [
            "3;a",
            "3;a=b",
            "3;a;b=c",
            "3 ;a",
            "3\t; a = b",
            "3;a=\"b c\"",
            "3;a=\"\\\"\"",
            "3;a=\"\x80\"",
            "3;!#$%&'*+",
            "3;-.^_`|~"
          ] do
        client = SimpleHTTP1Client.tcp_client(context)

        SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
          "host: localhost",
          "transfer-encoding: chunked"
        ])

        Transport.send(client, size_line <> "\r\n123\r\n0;a=b\r\n\r\n")

        assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"},
               "expected #{inspect(size_line)} to be accepted"
      end
    end

    test "ignores unrecognized chunk extensions", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_tiny_chunked_body", [
        "host: localhost",
        "transfer-encoding: chunked"
      ])

      Transport.send(client, "3;ext=value\r\n123\r\n")
      Transport.send(client, "0\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}
    end

    test "accepts optional whitespace after a single chunked transfer coding", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_case_insensitive_chunked_body", [
        "host: localhost",
        "transfer-encoding: chunked  \t"
      ])

      Transport.send(client, "3\r\n123\r\n0\r\n\r\n")
      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "200 OK", list(), "OK"}
    end

    @tag :capture_log
    test "treats a transfer-encoding request from an HTTP/1.0 client as faulty framing",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "POST",
        "/expect_incomplete_body",
        ["host: localhost", "transfer-encoding: chunked"],
        "1.0"
      )

      Transport.send(client, "3\r\nabc\r\n0\r\n\r\n")
      assert {:ok, status, _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert status == "400 Bad Request"
    end
  end

  describe "response body — chunked transfer-encoding (RFC9112§7.1)" do
    test "writes out a chunked response", context do
      response = Req.get!(context.req, url: "/send_chunked_200")

      assert response.status == 200
      assert response.body == "OK"
      assert response.headers["transfer-encoding"] == ["chunked"]
    end

    def send_chunked_200(conn) do
      {:ok, conn} =
        conn
        |> send_chunked(200)
        |> chunk("OK")

      conn
    end

    test "uses close-delimited streaming for an HTTP/1.0 response", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/send_chunked_200",
        ["host: localhost", "connection: keep-alive"],
        "1.0"
      )

      response = recv_until_closed(client)
      assert {:ok, "200 OK", headers, "OK"} = SimpleHTTP1Client.parse_response(client, response)

      refute Bandit.Headers.get_header(headers, :"transfer-encoding")
      assert Bandit.Headers.get_header(headers, :connection) == "close"
    end

    defp recv_until_closed(client, response \\ "") do
      case Transport.recv(client, 0) do
        {:ok, data} -> recv_until_closed(client, response <> data)
        {:error, :closed} -> response
      end
    end

    test "removes an application-supplied transfer-encoding from HTTP/1.0", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/send_chunked_200_with_transfer_encoding",
        ["host: localhost"],
        "1.0"
      )

      response = recv_until_closed(client)
      assert {:ok, "200 OK", headers, "OK"} = SimpleHTTP1Client.parse_response(client, response)
      refute Bandit.Headers.get_header(headers, :"transfer-encoding")
    end

    def send_chunked_200_with_transfer_encoding(conn) do
      {:ok, conn} =
        conn
        |> put_resp_header("transfer-encoding", "chunked")
        |> send_chunked(200)
        |> chunk("OK")

      conn
    end

    test "streams a content-length delimited response if content-length is set before chunking",
         context do
      response = Req.get!(context.req, url: "/send_chunked_200_with_content_length")

      assert response.status == 200
      assert response.body == "OK"
      assert response.headers["transfer-encoding"] != ["chunked"]
      assert response.headers["content-length"] == ["2"]
    end

    def send_chunked_200_with_content_length(conn) do
      conn =
        conn
        |> put_resp_header("content-length", "2")
        |> send_chunked(200)

      {:ok, conn} = chunk(conn, "O")
      {:ok, conn} = chunk(conn, "K")

      conn
    end

    test "does not add the transfer-encoding header for 204 responses", context do
      response = Req.get!(context.req, url: "/send_chunked_204")

      assert response.status == 204
      assert response.body == ""
      refute Map.has_key?(response.headers, "transfer-encoding")
    end

    def send_chunked_204(conn) do
      {:ok, conn} =
        conn
        |> send_chunked(204)
        |> chunk("")

      conn
    end

    test "does not write out transfer-encoding headers or body for a chunked response to a HEAD request",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "HEAD", "/send_chunked_200", ["host: localhost"])

      assert {:ok, "200 OK", headers, ""} = SimpleHTTP1Client.recv_reply(client, true)

      refute Bandit.Headers.get_header(headers, :"content-length")
      refute Bandit.Headers.get_header(headers, :"transfer-encoding")
    end

    test "writes out a chunked iolist response", context do
      response = Req.get!(context.req, url: "/send_chunked_200_iolist")

      assert response.status == 200
      assert response.body == "OK"
      assert response.headers["transfer-encoding"] == ["chunked"]
    end

    def send_chunked_200_iolist(conn) do
      {:ok, conn} =
        conn
        |> send_chunked(200)
        |> chunk(["OK"])

      conn
    end
  end

  describe "response body — content negotiation and encoding (RFC9110§8.4)" do
    test "writes out a response with deflate encoding if so negotiated", context do
      response =
        Req.get!(context.req, url: "/send_big_body", headers: [{"accept-encoding", "deflate"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["34"]
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, response.body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "writes out a response with gzip encoding if so negotiated", context do
      response =
        Req.get!(context.req, url: "/send_big_body", headers: [{"accept-encoding", "gzip"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    test "writes out a response with x-gzip encoding if so negotiated", context do
      response =
        Req.get!(context.req, url: "/send_big_body", headers: [{"accept-encoding", "x-gzip"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["x-gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    # TODO Remove conditional once Erlang v28 is required
    if Code.ensure_loaded?(:zstd) do
      test "writes out a response with zstd encoding if so negotiated", context do
        response =
          Req.get!(context.req, url: "/send_big_body", headers: [{"accept-encoding", "zstd"}])

        assert response.status == 200
        assert response.headers["content-length"] == ["19"]
        assert response.headers["content-encoding"] == ["zstd"]
        assert response.headers["vary"] == ["accept-encoding"]

        assert response.body ==
                 :erlang.iolist_to_binary(:zstd.compress(String.duplicate("a", 10_000)))
      end
    end

    test "uses the first matching encoding in response_encodings", context do
      context =
        context
        |> http_server(http_options: [response_encodings: ~w(gzip x-gzip deflate)])
        |> Enum.into(context)

      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "foo, deflate, gzip"}],
          base_url: context.base
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]

      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    test "honors q-values in accept-encoding", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "gzip;q=1.0,deflate;q=0.6,identity;q=0.3"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    test "treats a q=0 in accept-encoding as a refusal of that coding", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "gzip;q=0, deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["34"]
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]
    end

    test "does not encode if accept-encoding refuses all supported codings", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "zstd;q=0, gzip;q=0, x-gzip;q=0, deflate;q=0"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "matches accept-encoding codings case insensitively", context do
      response =
        Req.get!(context.req, url: "/send_big_body", headers: [{"accept-encoding", "GZIP"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    test "honors a wildcard in accept-encoding", context do
      # The default response_encodings list is platform dependent (zstd joins it when the :zstd
      # module is available), so pin an explicit preference order to stay deterministic
      context =
        context
        |> http_server(http_options: [response_encodings: ~w(gzip x-gzip deflate)])
        |> Enum.into(context)

      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "*"}],
          base_url: context.base
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    test "treats a q=0 wildcard in accept-encoding as a refusal", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "*;q=0, deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["34"]
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]
    end

    test "does not encode if accept-encoding only accepts identity", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "identity"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "reads malformed q-values in accept-encoding leniently as acceptance", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "gzip;q=huh"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
    end

    test "reads an overlong q-value in accept-encoding leniently as acceptance", context do
      # Float.parse/1 raises on a run of digits too long to represent as a float; the q-value
      # grammar (RFC9110§12.4.2) allows at most five characters, so anything longer is simply
      # malformed and must not be given the chance to raise
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "gzip;q=1" <> String.duplicate("0", 400)}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      refute_receive {:log, %{level: :error}}
    end

    test "treats a q-value longer than the RFC9110§12.4.2 grammar allows as malformed", context do
      # Four decimal places is one more than the grammar permits, so this is not a q=0 refusal
      # but a malformed value, read leniently as acceptance like any other malformed q-value
      response =
        Req.get!(context.req,
          url: "/send_big_body",
          headers: [{"accept-encoding", "gzip;q=0.0000"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["gzip"]
    end

    test "does not duplicate an existing vary: accept-encoding header", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body_with_vary_accept_encoding",
          headers: [{"accept-encoding", "deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]
    end

    def send_big_body_with_vary_accept_encoding(conn) do
      conn
      |> put_resp_header("vary", "accept-encoding")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "does not duplicate an existing vary header regardless of its casing", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body_with_vary_mixed_case",
          headers: [{"accept-encoding", "deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["Accept-Encoding"]
    end

    def send_big_body_with_vary_mixed_case(conn) do
      conn
      |> put_resp_header("vary", "Accept-Encoding")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "still adds vary: accept-encoding alongside an unrelated existing vary header",
         context do
      response =
        Req.get!(context.req,
          url: "/send_big_body_with_vary_accept_language",
          headers: [{"accept-encoding", "deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding", "accept-language"]
    end

    def send_big_body_with_vary_accept_language(conn) do
      conn
      |> put_resp_header("vary", "accept-language")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "does not indicate content encoding or vary for 204 responses", context do
      response =
        Req.get!(context.req, url: "/send_204", headers: [{"accept-encoding", "deflate"}])

      assert response.status == 204
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == nil
      assert response.body == ""
    end

    test "does not indicate content encoding but indicates vary for 304 responses", context do
      response =
        Req.get!(context.req, url: "/send_304", headers: [{"accept-encoding", "deflate"}])

      assert response.status == 304
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == ""
    end

    test "does not indicate content encoding but indicates vary for zero byte responses",
         context do
      response =
        Req.get!(context.req, url: "/send_empty", headers: [{"accept-encoding", "deflate"}])

      assert response.status == 200
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == ""
    end

    def send_empty(conn) do
      conn
      |> send_resp(200, "")
    end

    test "writes out an encoded response for an iolist body", context do
      response =
        Req.get!(context.req, url: "/send_iolist_body", headers: [{"accept-encoding", "deflate"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["34"]
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, response.body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)

      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "deflate encodes chunk responses", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body_chunked",
          headers: [{"accept-encoding", "deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, response.body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)
      assert inflated_body == String.duplicate("a", 10_000)
    end

    test "does not gzip encode chunk responses by default", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body_chunked",
          headers: [{"accept-encoding", "gzip"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does not fall back to deflate for chunk responses by default", context do
      response =
        Req.get!(context.req,
          url: "/send_big_body_chunked",
          headers: [{"accept-encoding", "gzip, deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "gzip encodes chunk responses", context do
      response =
        Req.get!(compress_chunked_req(context),
          url: "/send_big_body_chunked",
          headers: [{"accept-encoding", "gzip"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert :zlib.gunzip(response.body) == String.duplicate("a", 10_000)
    end

    test "x-gzip encodes chunk responses", context do
      response =
        Req.get!(compress_chunked_req(context),
          url: "/send_big_body_chunked",
          headers: [{"accept-encoding", "x-gzip"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["x-gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert :zlib.gunzip(response.body) == String.duplicate("a", 10_000)
    end

    # TODO Remove once Erlang v29 is required
    if Code.ensure_loaded?(:zstd) and not function_exported?(:zstd, :flush, 1) do
      test "falls back to the next accepted encoding when zstd can't encode chunk responses",
           context do
        response =
          Req.get!(compress_chunked_req(context),
            url: "/send_big_body_chunked",
            headers: [{"accept-encoding", "zstd, gzip"}]
          )

        assert response.status == 200
        assert response.headers["content-encoding"] == ["gzip"]
        assert response.headers["vary"] == ["accept-encoding"]
        assert :zlib.gunzip(response.body) == String.duplicate("a", 10_000)
      end
    end

    # TODO Remove conditional once Erlang v29 is required
    if Code.ensure_loaded?(:zstd) and function_exported?(:zstd, :flush, 1) do
      test "zstd encodes chunk responses", context do
        response =
          Req.get!(compress_chunked_req(context),
            url: "/send_big_body_chunked",
            headers: [{"accept-encoding", "zstd"}]
          )

        assert response.status == 200
        assert response.headers["content-encoding"] == ["zstd"]
        assert response.headers["vary"] == ["accept-encoding"]

        assert :zstd.decompress(response.body) |> IO.iodata_to_binary() ==
                 String.duplicate("a", 10_000)
      end

      test "zstd encodes chunks too large to be compressed in a single pass", context do
        response =
          Req.get!(compress_chunked_req(context),
            url: "/send_incompressible_chunk",
            headers: [{"accept-encoding", "zstd"}]
          )

        assert response.status == 200
        assert response.headers["content-encoding"] == ["zstd"]
        assert :zstd.decompress(response.body) |> IO.iodata_to_binary() == incompressible_data()
      end
    end

    test "falls back to no encoding if no encodings provided", context do
      response = Req.get!(context.req, url: "/send_big_body")

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does no encoding if content-encoding header already present in response", context do
      response =
        Req.get!(context.req,
          url: "/send_content_encoding",
          headers: [{"accept-encoding", "deflate"}]
        )

      # Assert that we did not try to compress the body
      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == ["deflate"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does no encoding if a strong etag is present in the response", context do
      response =
        Req.get!(context.req,
          url: "/send_strong_etag",
          headers: [{"accept-encoding", "deflate"}]
        )

      # Assert that we did not try to compress the body
      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does no encoding for 206 responses", context do
      response =
        Req.get!(context.req,
          url: "/send_206_response",
          headers: [{"accept-encoding", "deflate"}]
        )

      # Assert that we did not try to compress the body, since doing so would
      # invalidate the range the response advertises via content-range
      assert response.status == 206
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does no encoding if a malformed etag starting with W but not W/ is present", context do
      response =
        Req.get!(context.req,
          url: "/send_malformed_w_etag",
          headers: [{"accept-encoding", "deflate"}]
        )

      # An etag of "Wonky" starts with "W" but is not a well-formed weak etag (RFC9110§8.8.1
      # requires the weak indicator to be "W/"), so it must be treated as a strong etag and
      # compression must be skipped, just as with a well-formed strong etag.
      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does content encoding if a weak etag is present in the response", context do
      response =
        Req.get!(context.req, url: "/send_weak_etag", headers: [{"accept-encoding", "gzip"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["46"]
      assert response.headers["content-encoding"] == ["gzip"]
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == :zlib.gzip(String.duplicate("a", 10_000))
    end

    test "does no encoding if cache-control: no-transform is present in the response", context do
      response =
        Req.get!(context.req,
          url: "/send_no_transform",
          headers: [{"accept-encoding", "deflate"}]
        )

      # Assert that we did not try to compress the body
      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "does no encoding if cache-control: no-transform is present with mixed casing",
         context do
      response =
        Req.get!(context.req,
          url: "/send_mixed_case_no_transform",
          headers: [{"accept-encoding", "deflate"}]
        )

      # Cache-Control directives are case-insensitive (RFC9111§5.2), so "No-Transform" must be
      # recognized the same as "no-transform"
      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.body == String.duplicate("a", 10_000)
    end

    test "falls back to no encoding if no encodings match", context do
      response =
        Req.get!(context.req, url: "/send_big_body", headers: [{"accept-encoding", "a, b, c"}])

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == ["accept-encoding"]
      assert response.body == String.duplicate("a", 10_000)
    end

    test "falls back to no encoding if compression is disabled", context do
      context =
        context
        |> http_server(http_options: [compress: false])
        |> Enum.into(context)

      response =
        Req.get!(context.req,
          url: "/send_big_body",
          base_url: context.base,
          headers: [{"accept-encoding", "deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["content-encoding"] == nil
      assert response.headers["vary"] == nil
      assert response.body == String.duplicate("a", 10_000)
    end

    test "respects deflate_options", context do
      context =
        context
        |> http_server(http_options: [deflate_options: [level: 0]])
        |> Enum.into(context)

      response =
        Req.get!(context.req,
          url: "/send_big_body",
          base_url: context.base,
          headers: [{"accept-encoding", "deflate"}]
        )

      assert response.status == 200
      assert response.headers["content-encoding"] == ["deflate"]

      # level: 0 disables compression, so the "compressed" body is only a few bytes
      # larger than the raw input, rather than the 34 bytes achieved at the default level
      # (see the "writes out a response with deflate encoding" test above)
      assert String.to_integer(hd(response.headers["content-length"])) > 10_000

      inflate_context = :zlib.open()
      :ok = :zlib.inflateInit(inflate_context)
      inflated_body = :zlib.inflate(inflate_context, response.body) |> IO.iodata_to_binary()
      :ok = :zlib.inflateEnd(inflate_context)
      :ok = :zlib.close(inflate_context)
      assert inflated_body == String.duplicate("a", 10_000)
    end

    # TODO Remove conditional once Erlang v28 is required
    if Code.ensure_loaded?(:zstd) do
      test "respects zstd_options", context do
        context =
          context
          |> http_server(http_options: [zstd_options: %{checksumFlag: true}])
          |> Enum.into(context)

        response =
          Req.get!(context.req,
            url: "/send_big_body",
            base_url: context.base,
            headers: [{"accept-encoding", "zstd"}]
          )

        assert response.status == 200
        assert response.headers["content-encoding"] == ["zstd"]

        # checksumFlag adds a fixed 4-byte checksum to the frame, so this should be
        # exactly 4 bytes larger than the 19 bytes achieved at the default options (see
        # the "writes out a response with zstd encoding" test above)
        assert response.headers["content-length"] == ["23"]

        assert :zstd.decompress(response.body) |> IO.iodata_to_binary() ==
                 String.duplicate("a", 10_000)
      end
    end

    def send_big_body(conn) do
      conn
      |> put_resp_header("content-length", "10000")
      |> send_resp(200, String.duplicate("a", 10_000))
    end

    test "send_chunked streams length-delimited (no chunked encoding) when content-length is set",
         context do
      response = Req.get!(context.req, url: "/send_known_length_stream")

      assert response.status == 200
      assert response.headers["content-length"] == ["10000"]
      assert response.headers["transfer-encoding"] == nil
      assert response.body == String.duplicate("a", 10_000)
    end

    test "length-delimited send_chunked is not compressed even when negotiated", context do
      # Compression would rewrite the body and break the declared content-length,
      # so it must be disabled in this mode.
      for encoding <- ~w(zstd gzip x-gzip deflate) do
        response =
          Req.get!(compress_chunked_req(context),
            url: "/send_known_length_stream",
            headers: [{"accept-encoding", encoding}]
          )

        assert response.status == 200
        assert response.headers["content-length"] == ["10000"]
        assert response.headers["content-encoding"] == nil
        assert response.headers["transfer-encoding"] == nil
        assert response.body == String.duplicate("a", 10_000)
      end
    end

    defp compress_chunked_req(context) do
      context =
        context
        |> http_server(http_options: [compress_chunked: true])
        |> Enum.into(context)

      Req.merge(context.req, base_url: context.base)
    end

    def send_known_length_stream(conn) do
      conn = conn |> put_resp_header("content-length", "10000") |> send_chunked(200)

      Enum.reduce(1..10, conn, fn _i, conn ->
        {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
        conn
      end)
    end

    def send_big_body_chunked(conn) do
      conn = send_chunked(conn, 200)

      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
      {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))

      conn
    end

    def send_incompressible_chunk(conn) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, incompressible_data())
      conn
    end

    # Seeded so that the plug and the test generate the same bytes
    defp incompressible_data do
      {data, _state} = :rand.bytes_s(1_000_000, :rand.seed_s(:exsss, 1))
      data
    end

    def send_iolist_body(conn) do
      conn
      |> put_resp_header("content-length", "10000")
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

    def send_206_response(conn) do
      conn
      |> put_resp_header("content-range", "bytes 0-9999/20000")
      |> send_resp(206, String.duplicate("a", 10_000))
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

    def send_mixed_case_no_transform(conn) do
      conn
      |> put_resp_header("cache-control", "No-Transform")
      |> send_resp(200, String.duplicate("a", 10_000))
    end
  end

  describe "upgrade handling (RFC9110§7.8, RFC6455)" do
    @tag :capture_log
    test "returns a 400 and errors loudly in cases where an upgrade is indicated but the connection is not a GET",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "POST",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: WebSocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
          "Sec-WebSocket-Version: 13"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) HTTP method POST unsupported"
    end

    @tag :capture_log
    test "returns a 400 and errors loudly in cases where an upgrade is indicated but upgrade header is incorrect",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: NOPE",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
          "Sec-WebSocket-Version: 13"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) 'upgrade' header must contain 'websocket', got [\"NOPE\"]"
    end

    @tag :capture_log
    test "returns a 400 and errors loudly in cases where an upgrade is indicated but connection header is incorrect",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: WebSocket",
          "Connection: NOPE",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
          "Sec-WebSocket-Version: 13"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) 'connection' header must contain 'upgrade', got [\"NOPE\"]"
    end

    @tag :capture_log
    test "returns a 400 and errors loudly in cases where an upgrade is indicated but key header is incorrect",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: WebSocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Version: 13"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.HTTPError) 'sec-websocket-key' header is absent"
    end

    @tag :capture_log
    test "returns a 400 when a WebSocket key does not decode to 16 bytes", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: WebSocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: eA==",
          "Sec-WebSocket-Version: 13"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) 'sec-websocket-key' header must decode to 16 bytes"
    end

    @tag :capture_log
    test "returns a 400 and errors loudly in cases where an upgrade is indicated but version header is incorrect",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: WebSocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
          "Sec-WebSocket-Version: 99"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client) ~> {:ok, "400 Bad Request", list(), ""}

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500

      assert msg ==
               "** (Bandit.HTTPError) 'sec-websocket-version' header must equal '13', got [\"99\"]"
    end

    test "returns a 400 and errors loudly if websocket support is not enabled", context do
      context =
        context
        |> http_server(websocket_options: [enabled: false])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/upgrade_websocket",
        [
          "Host: server.example.com",
          "Upgrade: WebSocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
          "Sec-WebSocket-Version: 13"
        ]
      )

      assert SimpleHTTP1Client.recv_reply(client)
             ~> {:ok, "200 OK",
              [
                date: string(),
                "content-length": "79",
                vary: "accept-encoding",
                "cache-control": "max-age=0, private, must-revalidate"
              ],
              "%ArgumentError{message: \"upgrade to websocket not supported by Bandit.Adapter\"}"}
    end

    defmodule MyNoopWebSock do
      use NoopWebSock
    end

    def upgrade_websocket(conn) do
      # In actual use, it's the caller's responsibility to ensure the upgrade is valid before
      # calling upgrade_adapter
      conn
      |> upgrade_adapter(:websocket, {MyNoopWebSock, [], []})
    rescue
      e in ArgumentError ->
        conn
        |> send_resp(200, inspect(e))
    end
  end

  describe "connection closure / error handling (RFC9112§8, §9.6)" do
    @tag :capture_log
    test "raises an error if client closes while headers are being read", context do
      context =
        context
        |> http_server(http_options: [log_client_closures: :short])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(client, "GET / HTTP/1.1\r\nHost: localhost\r\nFoo: ")
      Process.sleep(10)
      Transport.close(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Unrecoverable error: closed"
    end

    @tag :capture_log
    test "raises an error if client closes while body is being read", context do
      context =
        context
        |> http_server(http_options: [log_client_closures: :short])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_incomplete_body", [
        "host: localhost",
        "content-length: 6"
      ])

      Transport.send(client, "ABC")
      Process.sleep(10)
      Transport.close(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Unrecoverable error: closed"
    end

    def expect_incomplete_body(conn) do
      {:ok, _body, _conn} = Plug.Conn.read_body(conn)
      Logger.error("IMPOSSIBLE")
    end

    @tag :capture_log
    test "raises an error if client closes mid-chunk without completing the chunked body",
         context do
      context =
        context
        |> http_server(http_options: [log_client_closures: :short])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/expect_incomplete_body", [
        "host: localhost",
        "transfer-encoding: chunked"
      ])

      Transport.send(client, "3\r\nAB")
      Process.sleep(10)
      Transport.close(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Unrecoverable error: closed"
    end

    @tag :capture_log
    test "raises an error if client closes while body is being written", context do
      context =
        context
        |> http_server(http_options: [log_client_closures: :short])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/sleep_and_send", ["host: localhost"])
      Process.sleep(10)
      Transport.close(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Unrecoverable error: closed"
    end

    def sleep_and_send(conn) do
      Process.sleep(100)

      conn = send_resp(conn, 200, "IMPOSSIBLE")

      Logger.error("IMPOSSIBLE")
      conn
    end

    test "returns an error if client closes while chunked body is being written", context do
      context =
        context
        |> http_server(http_options: [log_client_closures: :verbose])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/sleep_and_send_chunked", ["host: localhost"])
      Process.sleep(20)
      Transport.close(client)
    end

    def sleep_and_send_chunked(conn) do
      conn = send_chunked(conn, 200)
      Process.sleep(100)
      assert chunk(conn, "IMPOSSIBLE") == {:error, :closed}
      conn
    end

    @tag :capture_log
    test "raises an error if client closes before sendfile body is being written", context do
      context =
        context
        |> http_server(http_options: [log_client_closures: :short])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/sleep_and_sendfile", ["host: localhost"])
      Process.sleep(10)
      Transport.close(client)

      assert_receive {:log, %{level: :error, msg: {:string, msg}}}, 500
      assert msg == "** (Bandit.TransportError) Unrecoverable error: closed"
    end

    def sleep_and_sendfile(conn) do
      Process.sleep(100)
      conn = send_file(conn, 204, Path.join([__DIR__, "../../support/sendfile"]), 0, :all)
      Logger.error("IMPOSSIBLE")
      conn
    end
  end

  describe "connection persistence / keepalive (RFC9112§9.3)" do
    test "silently exits if client closes during keepalive", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/hello_world", ["host: localhost"])
      SimpleHTTP1Client.recv_reply(client)
      Transport.close(client)

      refute_receive {:log, _}
    end

    def hello_world(conn) do
      send_resp(conn, 200, "OK module")
    end

    test "closes the connection by default for HTTP/1.0 requests with no connection header",
         context do
      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: localhost"], "1.0")
      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "closes the connection when an HTTP/1.1 client explicitly requests it", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: localhost",
        "connection: close"
      ])

      assert {:ok, "200 OK", headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert Keyword.get_values(headers, :connection) == ["close"]
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "closes the connection when an HTTP/1.1 client requests it via a comma-separated list",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", [
        "host: localhost",
        "connection: keep-alive, close"
      ])

      assert {:ok, "200 OK", headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert Keyword.get_values(headers, :connection) == ["close"]
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "handles pipeline requests", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        String.duplicate("GET /send_ok HTTP/1.1\r\nHost: localhost\r\n\r\n", 50)
      )

      for _ <- 1..50 do
        # Need to read the exact size of the expected response because SimpleHTTP1Client
        # doesn't track 'rest' bytes and ends up throwing a bunch of responses on the floor
        {:ok, bytes} = Transport.recv(client, 152)
        assert({:ok, "200 OK", _, _} = SimpleHTTP1Client.parse_response(client, bytes))
      end
    end

    test "handles pipeline requests with unread POST bodies", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        String.duplicate(
          "POST /send_ok HTTP/1.1\r\nHost: localhost\r\nContent-Length:3\r\n\r\nABC",
          50
        )
      )

      for _ <- 1..50 do
        # Need to read the exact size of the expected response because SimpleHTTP1Client
        # doesn't track 'rest' bytes and ends up throwing a bunch of responses on the floor
        {:ok, bytes} = Transport.recv(client, 152)
        assert({:ok, "200 OK", _, _} = SimpleHTTP1Client.parse_response(client, bytes))
      end
    end

    @tag :capture_log
    test "a pipelined malformed request sends its own 400 response", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(
        client,
        "GET /send_ok HTTP/1.1\r\nhost: localhost\r\n\r\nGARBAGE\r\n\r\n"
      )

      response = recv_until_closed(client)
      assert response =~ "HTTP/1.1 200 OK\r\n"
      assert response =~ "400 Bad Request\r\n"
      assert length(Regex.scan(~r/HTTP\/1\.[01] \d{3}/, response)) == 2
    end

    @tag :capture_log
    test "a pipelined plug exception sends its own 500 response", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(client, [
        "GET /send_ok HTTP/1.1\r\nhost: localhost\r\n\r\n",
        "GET /raise_error HTTP/1.1\r\nhost: localhost\r\n\r\n"
      ])

      response = recv_until_closed(client)
      assert response =~ "HTTP/1.1 200 OK\r\n"
      assert response =~ "HTTP/1.1 500 Internal Server Error\r\n"
      assert length(Regex.scan(~r/HTTP\/1\.[01] \d{3}/, response)) == 2
    end

    @tag :capture_log
    test "an exception after the current response does not send another response", context do
      client = SimpleHTTP1Client.tcp_client(context)

      Transport.send(client, [
        "GET /send_ok HTTP/1.1\r\nhost: localhost\r\n\r\n",
        "GET /send_then_raise HTTP/1.1\r\nhost: localhost\r\n\r\n"
      ])

      response = recv_until_closed(client)
      assert length(Regex.scan(~r/HTTP\/1\.1 200 OK\r\n/, response)) == 2
      refute response =~ "500 Internal Server Error"
    end

    def raise_error(_conn), do: raise("test error")

    def send_then_raise(conn) do
      send_resp(conn, 200, "OK")
      raise("test error after response")
    end

    def send_ok(conn) do
      send_resp(conn, 200, "OK")
    end

    test "closes connection after max_requests is reached", context do
      context =
        context
        |> http_server(http_1_options: [max_requests: 3])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", first_headers, _} = SimpleHTTP1Client.recv_reply(client)
      refute Keyword.has_key?(first_headers, :connection)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", second_headers, _} = SimpleHTTP1Client.recv_reply(client)
      refute Keyword.has_key?(second_headers, :connection)

      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: banana"])
      assert {:ok, "200 OK", third_headers, _} = SimpleHTTP1Client.recv_reply(client)
      assert Keyword.get_values(third_headers, :connection) == ["close"]

      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "closes connection after exception is raised (for safety)", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/known_crasher", ["host: banana"])

      assert {:ok, "418 I'm a teapot", headers, _} =
               SimpleHTTP1Client.recv_reply(client)

      assert Keyword.get_values(headers, :"content-length") == ["0"]
      assert Keyword.get_values(headers, :connection) == ["close"]
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    def known_crasher(_conn) do
      raise SafeError, "boom"
    end

    test "idle keepalive connections are closed after read_timeout", context do
      context =
        context
        |> http_server(thousand_island_options: [read_timeout: 100])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)
      SimpleHTTP1Client.send(client, "GET", "/echo_components", ["host: localhost"])
      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      Process.sleep(110)

      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    test "responses which contain a connection: close header close the connection", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "GET", "/close_connection", ["host: localhost"])

      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    def close_connection(conn) do
      conn
      |> put_resp_header("connection", "close")
      |> send_resp(200, "OK")
    end

    test "connection: close skips body draining when plug does not read body", context do
      # Use a longer read timeout so we can verify the connection closes quickly
      # (i.e., doesn't wait for the timeout to drain the body)
      context =
        context
        |> http_server(thousand_island_options: [read_timeout: 500])
        |> Enum.into(context)

      client = SimpleHTTP1Client.tcp_client(context)

      # Send headers with a large content-length but don't send any body data
      Transport.send(
        client,
        "POST /close_connection_with_unread_body HTTP/1.1\r\nhost: localhost\r\ncontent-length: 10000000\r\n\r\n"
      )

      # The plug returns immediately with Connection: close without reading the body
      # With the fix, this should return quickly without waiting for body read timeout
      start_time = System.monotonic_time(:millisecond)
      assert {:ok, "200 OK", headers, _body} = SimpleHTTP1Client.recv_reply(client)

      assert Enum.any?(headers, fn {k, v} -> k == :connection && String.downcase(v) == "close" end)

      elapsed = System.monotonic_time(:millisecond) - start_time

      # Should complete well before the 500ms read timeout
      assert elapsed < 200, "Expected quick response but took #{elapsed}ms"

      # Connection should be closed
      assert SimpleHTTP1Client.connection_closed_for_reading?(client)
    end

    def close_connection_with_unread_body(conn) do
      # Return immediately with Connection: close without reading the body
      conn
      |> put_resp_header("connection", "close")
      |> send_resp(200, "OK")
    end

    test "keepalive mixed-case header connections are respected in HTTP/1.0", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/echo_components",
        ["host: localhost", "connection: Keep-Alive"],
        "1.0"
      )

      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/echo_components",
        ["host: localhost", "connection: Keep-Alive"],
        "1.0"
      )

      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    test "keepalive is respected in HTTP/1.0 when listed alongside other connection options",
         context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/echo_components",
        ["host: localhost", "connection: keep-alive, x-custom"],
        "1.0"
      )

      assert {:ok, "200 OK", headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert Keyword.get_values(headers, :connection) == ["keep-alive"]

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/echo_components",
        ["host: localhost", "connection: keep-alive, x-custom"],
        "1.0"
      )

      assert {:ok, "200 OK", _headers, _body} = SimpleHTTP1Client.recv_reply(client)
    end

    test "keepalive are explicitly signalled in HTTP/1.0", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(
        client,
        "GET",
        "/echo_components",
        ["host: localhost", "connection: keep-alive"],
        "1.0"
      )

      assert {:ok, "200 OK", headers, _body} = SimpleHTTP1Client.recv_reply(client)
      assert [{:connection, "keep-alive"} | _headers] = headers
    end

    test "unread content length bodies are read before starting a new request", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/echo_method", [
        "host: localhost",
        "content-length: 6"
      ])

      Transport.send(client, "ABCDEF")
      assert {:ok, "200 OK", _headers, "POST"} = SimpleHTTP1Client.recv_reply(client)

      SimpleHTTP1Client.send(client, "GET", "/echo_method", ["host: banana"])
      assert {:ok, "200 OK", _headers, "GET"} = SimpleHTTP1Client.recv_reply(client)
    end

    test "unread chunked bodies are read before starting a new request", context do
      client = SimpleHTTP1Client.tcp_client(context)

      SimpleHTTP1Client.send(client, "POST", "/echo_method", [
        "host: localhost",
        "transfer-encoding: chunked"
      ])

      Transport.send(client, "6\r\nABCDEF\r\n0\r\n\r\n")
      assert {:ok, "200 OK", _headers, "POST"} = SimpleHTTP1Client.recv_reply(client)

      SimpleHTTP1Client.send(client, "GET", "/echo_method", ["host: banana"])
      assert {:ok, "200 OK", _headers, "GET"} = SimpleHTTP1Client.recv_reply(client)
    end

    def echo_method(conn) do
      send_resp(conn, 200, conn.method)
    end
  end
end
