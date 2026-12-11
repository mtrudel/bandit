## 1.16.0 (11 Dec 2026)

### Enhancements

* Add a `shutdown_close` WebSocket option to set the close code (and reason) that Bandit sends
  when the server shuts down while a WebSocket connection is open. Also call the optional
  `c:WebSock.handle_shutdown/1` callback when the `WebSock` module implements it. The default is
  still 1000 (#766, thanks @chrismccord!)
* Send the values of the `age`, `content-length`, `etag`, `location`, `set-cookie` and
  `x-request-id` HTTP/2 response headers as literals that are not added to the HPACK table. Before,
  these one-off values filled the table and increased the memory use of the connection process
  (#757, thanks @mpettibone!)
* Let gzip responses use `deflate_options` (all options except `window_bits`), as deflate
  responses do (#758, thanks @mpettibone!)

### Changes

* Compress gzip and deflate responses at zlib level 4 by default, instead of level 6. Bodies are a
  few percent larger, for approximately 30% less CPU. Set `deflate_options: [level: 6]` to get the
  previous output (#758, thanks @mpettibone!)
* Increase the default HTTP/1 `max_header_length` from 10_000 to 32_768 bytes, so that RFC 9449
  DPoP proofs signed with ML-DSA keys are accepted (#764, thanks @neilberkman!)

## 1.15.0 (16 Nov 2026)

### Enhancements

* Hibernate a connection process to release the memory that its last request
  left. Set `hibernate_after` in `thousand_island_options[:genserver_options]` to
  change the delay; default is 15s (#743, thanks @mpettibone!)
* Do not compress response bodies smaller than 300 bytes, or responses with an
  already-compressed content type. Use the new `compress_threshold` and
  `incompressible_content_types` options to change this (#740, thanks
  @mpettibone!)
* Resolve common `Accept-Encoding` values without parsing them (#741, thanks @mpettibone!)
* Flatten HTTP/2 response bodies before they go to the connection process. Before, a large iolist
  body cost much more over HTTP/2 than over HTTP/1 (#753, thanks @mpettibone!)
* Accept `validate_utf8` as an alias of the `validate_text_frames` WebSocket option, as
  WebSockAdapter documents it (#744)

### Changes

* Pass a valid HTTP/2 CONNECT request (only `:method` and `:authority`) to the plug, as HTTP/1
  does. Reject a CONNECT request that has `:scheme` or `:path` (RFC 9113 §8.5) (#750, thanks
  @mpettibone!)
* Close the HTTP/2 connection with PROTOCOL_ERROR when a client opens a stream with an identifier
  lower than one it opened before (RFC 9113 §5.1.1). Before, the request was silently dropped
  (#749, thanks @mpettibone!)
* Reject an HTTP/2 `:method` that is not a token, or a `:path` that contains SP or HTAB, with a
  stream PROTOCOL_ERROR, as HTTP/1 does (#747, thanks @neilberkman!)
* Send a `date` header on Bandit's own error responses (RFC 9110 §6.6.1) (#752, thanks
  @mpettibone!)
* Apply `log_protocol_errors` to WebSocket protocol errors found after a frame is deserialized,
  such as a text frame that is not valid UTF-8. Before, these stopped the handler with a crash
  report (#746, thanks @neilberkman!)

### Fixes

* Log the count of HTTP/2 trailers instead of their contents. Before, a small HPACK-compressed
  trailer section could cause large CPU use and log volume (GHSA-j9wq-h5xx-5qx5, thanks
  @lupodevelop!)
* Apply `max_fragmented_message_size` to the first frame of a fragmented WebSocket message. Before,
  the limit was checked only when a continuation frame arrived (#739, thanks @mpettibone!)
* Read HTTP/1 chunked trailers with the body `read_timeout` and the configured header limits.
  Before, the trailer read used the socket's `read_timeout` (#738, thanks @mpettibone!)
* Send the final response to a HEAD request after an informational response. Before, the client
  got a 500 over HTTP/1 and a malformed response over HTTP/2 (#748, thanks @neilberkman!)
* Send HTTP/1.1 as the version of an error response to an HTTP/1.1 request that fails before the
  plug runs. Before, these went out as HTTP/1.0 (#734, thanks @mpettibone!)
* Stop the HTTP/2 handler with a valid GenServer stop tuple after it rescues an error. Before, the
  process exited with `bad_return_value` (#742, thanks @mpettibone!)

## 1.14.1 (28 Oct 2026)

### Changes

* Close an HTTP/1 connection after a 2xx response to CONNECT, as RFC 9110 §9.3.6 requires. Before,
  the connection stayed open and could serve a later request (#729, thanks @neilberkman!)
* Reject an HTTP/2 request whose `host` header does not match `:authority`, or that has more than
  one `host` header, with a stream PROTOCOL_ERROR (RFC 9113 §8.3.1) (#725, thanks @neilberkman!)
* Remove connection-specific header fields (`connection`, `keep-alive`, `proxy-connection`,
  `transfer-encoding` and `upgrade`) from HTTP/2 responses, as RFC 9113 §8.2.2 requires. Before,
  clients such as curl and Firefox reset the stream (#728, thanks @mpettibone!)

### Fixes

* Collect HTTP/2 request bodies into one binary, so that a body sent as many tiny DATA frames no
  longer uses many times its size in memory (GHSA-pxjf-g536-7r93, thanks @neilberkman!)
* Read `Accept-Encoding` q-values with the RFC 9110 §12.4.2 grammar. Before, a q-value with a very
  long integer part caused a 500 on every request (#733, thanks @mpettibone!)
* Remove trailing whitespace from HTTP/1 header values (RFC 9110 §5.5). Before, a `Host` header
  with a trailing space got a 400 (#731, thanks @mpettibone!)
* Reject an IPv6 literal authority with no colon before the port (for example `[::1]80`) (RFC 3986
  §3.2) (#730, thanks @neilberkman!)
* Send RST_STREAM for an oversized HTTP/2 header block as a stream error, and keep the HPACK
  decoder state (RFC 9113 §5.4.2) (#726, thanks @neilberkman!)

## 1.14.0 (26 Oct 2026)

### Changes

* Advertise a default HTTP/2 `max_concurrent_streams` of 500 and a default `max_header_list_size`
  of 262144 bytes in the initial SETTINGS frame. Before, both were unlimited. The entries of a
  SETTINGS frame are now sorted
* Refill the HTTP/2 connection receive window to 16 MiB as data arrives. Refill a stream receive
  window to 1 MiB only after the stream reads data. Before, the server granted 2^31-1 bytes on the
  first DATA frame
* Join HTTP/2 DATA frames into larger messages when a stream is slow to read. As a result,
  `read_body` can return more than `:length` bytes, up to the stream receive window
* Reset an HTTP/2 stream with ENHANCE_YOUR_CALM when it has 100 unread messages, and close the
  connection with ENHANCE_YOUR_CALM when a client sends more than 100 non-ACK SETTINGS frames in
  10 seconds
* Reset an HTTP/2 stream with STREAM_CLOSED when the client sends DATA or HEADERS after
  END_STREAM
* Send PROTOCOL_ERROR for DATA, WINDOW_UPDATE and RST_STREAM on an idle HTTP/2 stream, and report
  the last stream that the server started in the GOAWAY frame
* Reject an HTTP/1 absolute-form request target whose path `:erlang.decode_packet/3` reads
  differently from RFC 3986. As a result, a target with an empty path followed by a query (for
  example `http://host:80?a=b`) now gets 400. Before, its query was silently discarded
* Require the HTTP/1 request line to have exactly three words, and the version to be exactly
  `HTTP/1.1` or `HTTP/1.0`
* Accept optional whitespace before the `;` of a chunk extension, as RFC 9112 §7.1.1 permits
* Report port 0 in an absolute-form request target as `conn.port == 0`, the same as for a `Host`
  header. Before, it was reported as the scheme's default port
* After a server-initiated WebSocket close, close the connection when the close timeout passes,
  even if the peer keeps sending frames or sends nothing. The close timeout is the WebSock
  `timeout` option, else the `read_timeout`, else 60 seconds when the timeout is `:infinity`

### Fixes

* Enforce the HTTP/2 connection and stream receive windows, and count padding against them, so
  that a client cannot queue DATA without bound in a stream (CVE-2026-108525, thanks
  @PJUllrich!, GHSA-pxfw-2r8w-g3jv, thanks @manus-pi!)
* Limit concurrent HTTP/2 streams by default (GHSA-fmr8-qrvr-4ww5, thanks @neilberkman!)
* Bound an HTTP/2 body read with one deadline, which frames that carry no data do not restart
  (CVE-2026-115269, thanks @manus-pi!)
* Do not send work to every HTTP/2 stream on SETTINGS frames that do not change the initial window
  size, and keep pending sends in a queue (CVE-2026-108529, thanks @PJUllrich!)
* Limit the decoded HTTP/2 header list size by default (CVE-2026-109584, thanks @PJUllrich!,
  GHSA-ggpf-wvx5-f4h8, thanks @neilberkman!)
* Cap the HTTP/2 HPACK encoder table at 4096 bytes, whatever size the client requests
  (CVE-2026-110499, thanks @PJUllrich!)
* Keep the HTTP/2 connection state and HPACK decoder state when a stream error occurs in the
  middle of a read, so that per-connection limits still apply (CVE-2026-111103, thanks
  @PJUllrich!, GHSA-q48c-59mm-jx3c, thanks @neilberkman!)
* Collect chunked HTTP/1 request bodies into one binary, so that a body sent as many tiny chunks
  no longer uses many times its size in memory (CVE-2026-111101, thanks @PJUllrich!)
* Validate HTTP/1 chunk extensions against the RFC 9112 §7.1.1 grammar, and require CRLF at the
  end of each trailer line, to prevent request smuggling (CVE-2026-114216, thanks @PJUllrich!)
* Limit the digits parsed in `content-length` and port values, to prevent quadratic parsing time
  (CVE-2026-113436, thanks @PJUllrich!)
* Take the port of an HTTP/1 absolute-form request target from the request line. Before,
  `:erlang.decode_packet/3` wrapped a large port (`host:4294967376` was read as port 80), and
  ignored a port that it could not parse
* Reject HTTP/1 versions that `:erlang.decode_packet/3` wraps or reads loosely (for example
  `HTTP/4294967297.1`, `HTTP/01.01` or `HTTP/1.1x`)
* Coalesce small WebSocket continuation frames as they arrive, so that a fragmented message of
  1 byte fragments cannot hold far more memory than `max_fragmented_message_size`
  (CVE-2026-114213, thanks @PJUllrich!)
* Do not send WebSocket frames or process messages to the WebSock after a server-initiated close
  (CVE-2026-110314, thanks @PJUllrich!)
* Coalesce the TCP packets of a WebSocket frame as they arrive, so that a frame sent as many
  1 byte packets cannot hold far more memory than `max_frame_size`

## 1.13.1 (15 Oct 2026)

### Reverts

* Revert the stale conn check added in 1.13.0 (#668), since a number of valid
code paths in Phoenix depend on stale conns (notably, `Plug.Parsers` errors rendered by `Phoenix.Endpoint.RenderErrors`). See https://github.com/elixir-plug/plug/issues/1331

## 1.13.0 (15 Oct 2026)

### Enhancements

* Add a `compress_chunked` option to compress chunked responses with gzip and zstd (#707, thanks @iStefo!)
* Clarify `inet6` option behaviour on dual-stack platforms (#709, #700, thanks @adelton!)
* Unroll WebSocket masking over 32-byte blocks (#674, thanks @mpettibone!)
* Drain HTTP/2 pending sends without repeated List.delete/2 (#673, thanks @mpettibone!)
* Short-circuit header token lookup on the first match (#699, thanks @claytongentry!)
* Scope the workflow tokens to what each job actually uses (#702, thanks @Totara-thib!)
* Add a Plumber check and score badge (#712, thanks @Totara-thib!)
* Fix recent releases changelog headings in docs (#672, thanks @dinokovac-river!)

### Changes

* Require Thousand Island 1.6, and use the peername it now captures when it accepts a connection
  (#718)
* Require hpax 1.1 and drop the nil field value workaround (#706, thanks @acrogenesis!)
* Report `conn.port` as an integer for `CONNECT` requests, as `Plug.Conn` requires
* Close idle connections which send no bytes silently instead of answering 408 (#689, thanks @tomciopp!)
* RFC Conformance: Enforce Host requirements for HTTP/1.1 targets (#679, thanks @mpettibone!)
* RFC Conformance: Complete HTTP/2 field validation (#680, thanks @mpettibone!)
* RFC Conformance: Validate HTTP/2 content length on initial END_STREAM (#681, thanks @mpettibone!)
* RFC Conformance: Enforce HTTP/2 trailer field section requirements (#682, thanks @mpettibone!)
* RFC Conformance: Validate request transfer coding before Plug dispatch (#683, thanks @mpettibone!)
* RFC Conformance: Fix HTTP/1.0 streaming response framing (#684, thanks @mpettibone!)
* RFC Conformance: Accept empty non-final WebSocket continuation frames (#685, thanks @mpettibone!)
* RFC Conformance: Validate WebSocket client keys (#686, thanks @mpettibone!)

### Fixes

* Validate the authority of HTTP/1 absolute-form and authority-form request targets against the
  same grammar as the `Host` header (GHSA-v53v-9hvg-37jf, thanks @euriconicacio!)
* Bound HTTP/2 sends blocked on a send window by progress, so that a trickle of window updates
  can no longer keep a stream pinned indefinitely (GHSA-69m6-wcv4-rwcf, thanks @tomciopp!)
* Reject control bytes in HTTP/1 request targets (#713, #711, thanks @PJUllrich!)
* Fix crash when a client resets an HTTP/1 connection before Bandit reads its peer address (#718, #717, thanks @mhsdef!)
* Drain all queued HTTP/2 DATA frames of an unread body once a response has been sent (#710, #697, thanks @jamilbk!)
* Preserve independent error responses on HTTP/1 keep-alive and pipelined requests, and frame empty
  4xx/5xx error responses with `Content-Length: 0` (#705, thanks @jeregrine!)
* Close instead of draining when a plug never honors Expect: 100-continue (#695, thanks @tomciopp!)
* Fix chunked read_body(length: 0) falsely completing the body (#691, thanks @tomciopp!)
* Observe RST_STREAM while blocked on the stream send window (#688, thanks @tomciopp!)
* Report only actually written bytes in resp_body_bytes (#692, thanks @tomciopp!)
* Count each received WebSocket wire frame exactly once in telemetry (#693, thanks @tomciopp!)
* Don't treat max_inflate_ratio as a permessage deflate wire parameter (#678, thanks @tomciopp!)
* Don't compress 206 Partial Content responses (#677, thanks @tomciopp!)
* Guard against stale conn reuse in Bandit.Adapter (#668)

## 1.12.5 (20 Aug 2026)

### Changes

* Bound and cancel HTTP/2 sends blocked on the connection window (GHSA-xj8g-532w-jv94) (#671)
* Honor Accept-Encoding q-values, the wildcard, and case-insensitive codings (#665)
* Treat proxy-connection as a connection-specific header in HTTP/2 (#632)
* Return FRAME_SIZE_ERROR for HEADERS/DATA frames too short for their flags (#652)
* Treat abortive-close posix reasons as client closures in logging (#663)

### Fixes

* Validate HTTP/2 header field values for CR/LF/NUL (GHSA-x3gh-xhj4-3vq8) (#670)
* Use PROTOCOL_ERROR for a zero WINDOW_UPDATE increment (#656)
* Reject send_file ranges past EOF instead of emitting a negative Content-Length (#653)
* Reject compressed WebSocket control frames regardless of the fin bit (#651)
* Enforce the RFC9112 chunk-size grammar and reject repeated transfer-encoding (#631)
* Fix typos (#627)
* Fix non-deterministic compile-time code (#646)

### Enhancements

* Lazily precompile the invalid-field-value match pattern (#662)
* Add tests for untested configuration options (#659)
* Match the weak-etag prefix W/ explicitly (#657)
* Do not duplicate an existing vary: accept-encoding header (#658)
* Honor the close/keep-alive token inside a comma-separated Connection header (#655)
* Initialize the per-stream receive window from the advertised initial_window_size (#654)
* Keep track of body_length to avoid list iterations (#645)
* Avoid per-header length/1 and option lookups in do_read_headers! (#614) (#626)

## 1.12.4 (27 July 2026)

### Fixes

* Properly send Connection: close header when client requests closure (#617)
* Disallow transfer-encoding on HTTP/1.0 connections (#618)
* Reject requests with multiple Host headers (#619)
* Reject malformed header lines (#620)
* Fix handling of chunk extensions (#621)

### Enhancements

* Tighten up CI against supply chain attacks (#623, thanks @Totara-thib!)
* Reorganize and increase coverage of HTTP/1 tests to better match RFC structure (#616)
* Tolerate a leading newline on HTTP/1 requests (#622)
* Send "100 Continue" interim response before reading body if client requests it (#624)

## 1.12.3 (25 July 2026)

### Enhancements

* Cache connection-level data between HTTP/1 keepalives (#603, thanks @preciz!)

## 1.12.2 (25 July 2026)

### Enhancements

* Improve internal HTTP/2 error handling to be better about closing stream/connection
* Coalesce header and body in to single transport send (#606, thanks @NelsonVides!)
* Improve compression behaviour when streaming an explicitly length delimited body (#605, thanks @elibosley!)
* Quiet WebSocket deserialization errors, add verbosity config lever (#610, thanks @ericmj!)
* Send connection: close when we're at max_requests (#613, thanks @joshdchang!)

### Fixes

* Fix bogus check for unmasked WebSocket frames
  (https://github.com/mtrudel/bandit/security/advisories/GHSA-rhh8-5xw9-c3gm,
  thanks @lukaszsamson!)
* Enforce max_header_list_size if overridden
  (https://github.com/mtrudel/bandit/security/advisories/GHSA-9q5m-g6v3-6772,
  thanks @lukaszsamson!)

## 1.12.1 (24 July 2026)

### Fixes

* Fix DoS issue with fragmented WebSocket frames (CVE-2026-65623, thanks @PJUllrich!)

## 1.12.0 (5 June 2026)

### Changes

* Incorporate changes from Thousand Island 1.5, improving the separation of
local GenServer timeouts and network facing timeouts (#597 &
https://thousand-island.hexdocs.pm/changelog.html#1-5-0-1-jun-2026)

### Fixes

* Properly handle mixed-case Transfer-Encoding headers (#590, thanks @mize85!)

### Enhancements

* Internal improvements to HTTP/1 body read functions (#588)

## 1.11.1 (13 May 2026)

### Fixes

* Improve handling of large chunked request bodies (CVE-2026-39803, #585, thanks @PJUllrich & @maennchen!)
* Improve handling of request trailers (CVE-2026-39806, #585, thanks @PJUllrich & @maennchen!)

### Changes

* We no longer disallow `.` and `..` path components in HTTP/2 absolute paths (#581)

## 1.11.0 (1 May 2026)

### Fixes

* Fix WebSocket inflate vulnerability (CVE-2026-39804, commit 8156921, thanks @PJUllrich & @maennchen!)
* Fix WebSocket continuation frame handling vulnerability (CVE-2026-42786, commit 21612c7, thanks @PJUllrich & @maennchen!)
* Fix HTTP/2 frame size parsing vulnerability (CVE-2026-42788, commit 1e8e559, thanks @PJUllrich & @maennchen!)
* Improve handling of zero/negative length & offset parameters to send_file (#580, thanks @PJUllrich & @maennchen!)

### Enhancements

* Define a new `max_inflate_ratio` WebSocket configuration option that defines a
  maximum allowable decompression ratio to help mitigate inflate bombing. Defaults to 25:1
* Define a new `max_fragmented_message_size` WebSocket configuration option
  which defines the maximum allowed WebSocket frame size (inclusive of
  continuation frames). Defaults to 8MB

### Changes

* The default value of the `max_frame_size` WebSocket option has changed from `:infinity` to 8MB
* Zero length non-fin continuation frames are now disallowed (we now skip Autobahn 6.1.2 as a result)
* Multiple content-length fields in an HTTP/1 request are now disallowed (CVE-2026-39805, commit f2ca636, thanks @PJUllrich & @maennchen!)
* We now *only* use the underlying transport when determining scheme (CVE-2026-39807, commit 45feea2, thanks @PJUllrich & @maennchen!)

## 1.10.4 (25 Mar 2026)

### Enhancements

* Support `{:shutdown, :disconnected}` as a normal WebSocket result code (#576, thanks @wwitek-whatnot!)

## 1.10.3 (22 Feb 2026)

### Enhancements

* Support authority form requests for CONNECT requests (#571)
* Narrow acceptance of asterisk form requests to OPTIONS requests (#571)
* Detect client disconnect on timeout in ensure_completed (#566, thanks @pepicrft!)
* Improve http2 sendfile streaming (#565, thanks @elibosley!)

## 1.10.2 (22 Jan 2026)

### Enhancements

* Distinguish client disconnects from genuine body read timeouts (#564, thanks @pepicrft!)

## 1.10.1 (5 Jan 2026)

### Changes

* Change default preference order for compression methods to be 'zstd (if present), gzip, deflate' (#562)

### Fixes

* Allow `:zstd_options` key to be set in config (#558, thanks @Fudoshiki!)
* Fix error where deflate responses weren't always completely sent (#559, thanks @josevalim!)

## 1.10.0 (29 Dec 2025)

### Enhancements

* Expose `response_encodings` to allow specifying an explicit preference order to compression encodings (#555)

## 1.9.0 (12 Dec 2025)

### Enhancements

* Skip body draining when Connection: close is set (#546, thanks @pepicrft!)
* Make deflate options for WebSockets configurable (#540, thanks @proxima!)
* Mitigate HTTP/2 rapid reset attacks (#533, thanks @NelsonVides!)
* Implement improved respect for SETTINGS_MAX_CONCURRENT_STREAMS (#524, thanks @NelsonVides!)
* Support zstd HTTP compression (#514, thanks @mattmatters!)

## 1.8.0 (18 Aug 2025)

### Enhancements

* If the user has set a `content-length` header when calling `send_chunked/3`,
the response is streamed via content-length delimited framing and not chunked (#510)

## 1.7.0 (29 May 2025)

### Enhancements

* Add support for new `get_sock_data/1` and `get_ssl_data/1` callbacks from Plug 1.18 (#497)
* Honour server-sent `Connection: close` headers (#495, thanks @ruslandoga!)

### Fixes

* Don't overwrite non-default HTTP/2 settings when receiving HTTP/2 settings (#494, thanks @ns-blee!)
* Fix handling of early-connection error handling in HTTP/2 (#486)

## 1.6.11 (31 Mar 2025)

### Changes

* Ensure that HTTP/1 request headers are sent to the Plug in the order they're
sent (#482)
* Do not populate the `cookies` header with an empty string if no cookies were
sent in HTTP/2 (#483)

## 1.6.10 (25 Mar 2025)

### Fixes

* Fix bug introduced when closing compressed websock connections in certain circumstances (#478)

### Enhancements

* Standardize & document the format of messages sent to HTTP/2 Stream processes (#481)

## 1.6.9 (21 Mar 2025)

### Fixes

* Do not close compression context before calling websock close callback (#462,
  thanks @thiagopromano!)

## 1.6.8 (5 Mar 2025)

### Fixes

* Do not send stream WINDOW_UPDATEs on the last data frame of a stream

### Enhancements

* Add `status` to the telemetry metadata emitted on WebSocket upgrades (#466)

## 1.6.7 (30 Jan 2025)

### Changes

* Consider timeouts when reading HTTP/1 headers as a connection error and not an HTTP error
* Enhance logging for WebSocket deflation errors

## 1.6.6 (25 Jan 2025)

### Fixes

* Consider closures during HTTP/1 header reading as a socket error to silence them by default via `log_client_closures` config flag
* Send `connection: close` when closing connection on error per RFC9112§9.6

### Enhancements

* Add experimental opt-in trace logging to help diagnose hard to reproduce errors
* Move CI to 1.18 & improve tests (#459, #461, thanks @grzuy!)

## 1.6.5 (15 Jan 2025)

### Fixes

* Fix regression introduced in 1.6.1 where we would not send headers set by the Plug during WebSocket upgrades (#458)

### Enhancements

* Properly normalize Erlang errors before emitting telemetry and logged crash_reason (#455, thanks @grzuy!)

## 1.6.4 (11 Jan 2025)

### Fixes

* Fix error in socket setup error handling introduced in 1.6.2 (thanks @danielspofford!)

## 1.6.3 (8 Jan 2025)

### Fixes

* Always close HTTP/1 connection in any case where an error comes out of the plug (#452, thanks @zookzook!)
* Fix dialyzer warning introduced by Thousand Island 1.3.9

## 1.6.2 (4 Jan 2025)

### Enhancements

* Send telemetry events on Plugs that throw or exit (#443)
* Improve test robustness & speed (#446)
* Read a minimal number of bytes when sniffing for protocol (#449)
* Add `plug` and `websock` to logging metadata whenever possible (#448)
* Add `plug` and `websock` to telemetry metadata whenever possible (#447)
* Silently eat Bandit.TransportError errors during HTTP/1 error fallback handling

### Fixes

* Bump hpax to 1.0.2, fixes https://github.com/phoenixframework/phoenix/issues/6020 (thanks @krainboltgreene!)
* Fix cases where we would desync on pipelined POST requests (#442)

### Changes

* Unwrap Plug.Conn.WrapperErrors raised by Plug and handle the wrapped error per policy
* Surface socket setup errors as Bandit.TransportError for consistency in logging

## 1.6.1 (6 Dec 2024)

### Enhancements

* Add deflate support when sending chunked responses (#429)

### Fixes

* Bring in updated HPAX to fix HTTP/2 error cases seen in AWS load balancing
  environments (#392)
* Improve handle of pipelined HTTP/1.1 requests (#437)
* Improve error handling when dealing with socket errors (#433)

### Changes

* Use `Plug.Call.inform/2` to send websocket upgrades (#428)

## 1.6.0 (18 Nov 2024)

### Enhancements

* Add framework for supporting optimized native code on various hot paths (#394,
  thanks @alisinabh!)
* Pass conn and exception data as logger metadata (#417 & #420, thanks @grzuy!)
* Loosen hpax dependency requirements
* Add `log_client_closures` http option, defaulting to false (#397, thanks @goncalotomas!)
* Handle plugs that throw a result (#411, thanks @grzuy!)

### Fixes

* Improve content-length send logic per RFC9110§8.6/8.7
* Explicitly signal keepalives in HTTP/1.0 requests

### Changes

* Fix typo & clarify docs
* Update security policy

## 1.5.7 (1 Aug 2024)

### Changes

* Timeouts encountered while reading a request body will now result in a `408
  Request Timeout` being returned to the client by way of a `Bandit.HTTPError`
  being raised. Previously, a `:more` tuple was returned (#385, thanks
  @martosaur!)

## 1.5.6 (1 Aug 2024)

### Fixes

* Improve handling of the end of stream condition for HTTP/2 requests that send
  a body which isn't read by the Plug (#387, thanks @fekle!)

## 1.5.5 (19 Jun 2024)

### Changes

* Add `domain: [:bandit]` to the metadata of all logger calls
* Bring logging of early-connect HTTP2 errors under the `log_protocol_errors` umbrella

## 1.5.4 (14 Jun 2024)

### Changes

* Raise HTTP/2 send window timeouts as stream errors so that they're logged as
  protocol errors (thanks @hunterboerner!)

## 1.5.3 (7 Jun 2024)

### Changes

* Add `:short` and `:verbose` options to `log_protocol_errors` configuration
  option. **Change default value to `:short`, which will log protocol
  errors as a single summary line instead of a full stack trace**
* Raise `Bandit.HTTPError` errors when attempting to write to a closed client
  connection (except for chunk/2 calls, which now return `{:error, reason}`).
  Unless otherwise caught by the user, these errors will bubble out past the
  configured plug and terminate the plug process. This closely mimics the
  behaviour of Cowboy in this regard (#359)
* Respect the plug-provided content-length on HEAD responses (#353, thanks
  @meeq!)
* Minor changes to how 'non-system process dictionary entries' are identified

### Fixes

* No longer closes on HTTP/1 requests smaller than the size of the HTTP/2
  preamble
* Close deflate contexts more eagerly for reduced memory use

## 1.5.2 (10 May 2024)

### Fixes

* Don't crash on non-stringable process dictionary keys (#350, thanks
  @ryanwinchester, @chrismccord!)

## 1.5.1 (10 May 2024)

### Enhancements

* Process dictionary is now cleared of all non-system process dictionary entries
  between keepalive requests (#349)
* Explicitly run a GC before upgrading a connection to websocket (#348)
* Improve docs around deflate options (thanks @kotsius!)

## 1.5.0 (21 Apr 2024)

### Enhancements

* Bandit now respects an exception's conformance to `Plug.Exception` when
  determining which status code to return to the client (if the plug did not
  already send one). Previously they were always returned as 500 (for HTTP/1)
  or an 'internal error' stream error (for HTTP/2)
* Bandit now only logs the stacktrace of plug-generated exceptions whose status
  code (as determined by `Plug.Exception.status/1`) is contained within the new
  `log_exceptions_with_status_codes` configuration option (defaulting to
  `500..599`)
* As a corollary to the above, Bandit request handler processes no longer exit
  abnormally in the case of plug-generated exceptions

### Changes

* HTTP semantic errors encountered in an HTTP/2 request are returned to the
  client using their proper status code instead of as a 'protocol error' stream
  error

## 1.4.2 (2 Apr 2024)

### Enhancements

* Support top-level :inet and :inet6 options for Plug.Cowboy compatibility (#337)

## 1.4.1 (27 Mar 2024)

### Changes

* **BREAKING CHANGE** Move `log_protocol_errors` configuration option into
  shared `http_options` top-level config (and apply it to HTTP/2 errors as well)
* **BREAKING CHANGE** Remove `origin_telemetry_span_context` from WebSocket
  telemetry events
* **BREAKING CHANGE** Remove `stream_id` from HTTP/2 telemetry events
* Add `conn` to the metadata of telemetry start events for HTTP requests
* Stop sending WebSocket upgrade failure reasons to the client (they're still
  logged)

### Fixes

* Return HTTP semantic errors to HTTP/2 clients as protocol errors instead of
  internal errors

## 1.4.0 (26 Mar 2024)

> [!WARNING]
> **IMPORTANT** Phoenix users MUST upgrade to WebSockAdapter `0.5.6` or newer when
> upgrading to Bandit `1.4.0` or newer as some internal module names have changed

### Enhancements

* Complete refactor of HTTP/2. Improved process model is MUCH easier to
  understand and yields about a 10% performance boost to HTTP/2 requests (#286 /
  #307)
* Substantial refactor of the HTTP/1 and HTTP/2 stacks to share a common code
  path for much of their implementations, with the protocol-specific parts being
  factored out to a minimal `Bandit.HTTPTransport` protocol internally, which
  allows each protocol to define its own implementation for the minimal set of
  things that are different between the two stacks (#297 / #329)

### Changes

* **BREAKING CHANGE** Move configuration options that are common between HTTP/1
  and HTTP/2 stacks into a shared `http_options` top-level config
* **BREAKING CHANGE** The HTTP/2 header size limit options have been deprecated,
  and have been replaced with a single `max_header_block_size` option. The setting
  defaults to 50k bytes, and refers to the size of the compressed header block
  as sent on the wire (including any continuation frames)
* **BREAKING CHANGE** Remove `req_line_bytes`, `req_header_bytes`, `resp_line_bytes` and
  `resp_header_bytes` from HTTP/1 request telemetry measurements
* **BREAKING CHANGE** Remove `status`, `method` and `request_target` from
  telemetry metadata. All of this information can be obtained from the `conn`
  struct attached to most telemetry events
* **BREAKING CHANGE** Re-reading a body that has already been read returns `{:ok,
  "", conn}` instead of raising a `Bandit.BodyAlreadyReadError`
* **BREAKING CHANGE** Remove `Bandit.BodyAlreadyReadError`
* **BREAKING CHANGE** Remove h2c support via Upgrade header. This was deprecated
  in RFC9113 and never in widespread use. We continue to support h2c via prior
  knowledge, which remains the only supported mechanism for h2c in RFC9113
* Treat trailing bytes beyond the indicated content-length on HTTP/1 requests as
  an error
* Surface request body read timeouts on HTTP/1 requests as `{:more...}` tuples
  and not errors
* Socket sending errors are no longer surfaced on chunk sends in HTTP/1
* We no longer log if processes that are linked to an HTTP/2 stream process
  terminate unexpectedly. This has always been unspecified behaviour so is not
  considered a breaking change
* Calls of `Plug.Conn` functions for an HTTP/2 connection must now come from the
  stream process; any other process will raise an error. Again, this has always
  been unspecified behaviour
* We now send an empty DATA frame for explicitly zero byte bodies instead of
  optimizing to a HEADERS frame with end_stream set (we still do so for cases
  such as 204/304 and HEAD requests)
* We now send RST_STREAM frames if we complete a stream and the remote end is
  still open. This optimizes cases where the client may still be sending a body
  that we never consumed and don't care about
* We no longer explicitly close the connection when we receive a GOAWAY frame

## 1.3.0 (8 Mar 2024)

### Enhancements

* Run an explicit garbage collection between every 'n' keepalive requests on the same HTTP/1.1 connection in order to keep reported (but not actual!) memory usage from growing over time. Add `gc_every_n_keepalive_requests` option to configure this (default value of
  `5`). #322, thanks @ianko & @Nilsonn!)
* Add `log_protocol_errors` option to optionally quell console logging of 4xx errors generated by Bandit. Defaults to `true` for now; may switch to `false` in the future based on adoption (#321, thanks @Stroemgren!)

### Changes

* Don't send a `transfer-encoding` header for 1xx or 204 responses (#317, thanks
  @mwhitworth!)

## 1.2.3 (23 Feb 2024)

### Changes

* Log port number when listen fails (#312, thanks @jonatanklosko!)
* Accept mixed-case keepalive directives (#308, thanks @gregors!)

## 1.2.2 (16 Feb 2024)

### Changes

* Reset Logger metadata on every request

## 1.2.1 (12 Feb 2024)

### Changes

* Disable logging of unknown messages received by an idle HTTP/1 handler to
  avoid noise on long polling clients. This can be changed via the
  `log_unknown_messages` http_1 option (#299)

## 1.2.0 (31 Jan 2024)

### Enhancements

* Automatically pull in `:otp_app` value in Bandit.PhoenixAdapter (thanks
  @krns!)
* Include response body metrics for HTTP/1 chunk responses

### Fixes

* Fix broken HTTP/1 inform/3 return value (thanks @wojtekmach!)
* Maintain HTTP/1 read timeout after receiving unknown messages

## 1.1.3 (12 Jan 2024)

### Fixes

* Do not send a fallback response if the plug has already sent one (#288 & #289, thanks @jclem!)

### Changes

* Packagaing improvements (#283, thanks @wojtekmach!)

## 1.1.2 (20 Dec 2023)

### Fixes

* Fix support for proplist-style arguments (#277, thanks @jjcarstens!)
* Speed up WebSocket framing (#272, thanks @crertel!)
* Fix off-by-one error in HTTP2 sendfile (#269, thanks @OrangeDrangon!)
* Improve mix file packaging (#266, thanks @patrickjaberg!)

## 1.1.1 (14 Nov 2023)

### Fixes

* Do not advertise disabled protocols via ALPN (#263)

## 1.1.0 (2 Nov 2023)

### Changes

* Messages sent to Bandit HTTP/1 handlers no longer intentionally crash the
  handler process but are now logged in the same manner as messages sent to a
  no-op GenServer (#259)
* Messages regarding normal termination of monitored processes are no longer
  handled by the WebSocket handler, but are now passed to the configured
  `c:WebSock.handle_info/2` callback (#259)

### Enhancements

* Add support for `Phoenix.Endpoint.server_info/1` (now in Phoenix main; #258)
* Add support for `:max_heap_size` option in WebSocket handler (introduced in
  websock_adapter 0.5.5; #255, thanks @v0idpwn!)

## 1.0.0 (18 Oct 2023)

### Changes

* Remove internal tracking of remote `max_concurrent_streams` setting (#248)

## 1.0.0-pre.18 (10 Oct 2023)

### Fixes

* Fix startup when plug module has not yet been loaded by the BEAM

## 1.0.0-pre.17 (9 Oct 2023)

### Enhancements

* Support function based plugs & improve startup analysis of plug configuration
  (#236)
* Improve keepalive support when Plug does not read request bodies (#244)
* Improve logic around not sending bodies on HEAD requests (#242)

### Changes

* Internal refactor of WebSocket validation (#229)


## 1.0.0-pre.16 (18 Sep 2023)

### Changes

* Use protocol default port in the event that no port is provided in host header (#228)

### Fixes

* Improve handling of iolist response bodies (#231, thanks @travelmassive!)

## 1.0.0-pre.15 (9 Sep 2023)

### Fixes

* Fix issue with setting remote IP at connection startup (#227, thanks @jimc64!)

## 1.0.0-pre.14 (28 Aug 2023)

### Enhancements

* Add `Bandit.PhoenixAdapter.bandit_pid/2` (#212)
* Return errors to `Plug.Conn.Adapter.chunk/2` HTTP/1 calls (#216)

### Changes

* `Plug.Conn` function calls must come from the process on which `Plug.call/2` was called (#217, reverts #117)

## 1.0.0-pre.13 (15 Aug 2023)

### Enhancements

* Add ability to send preamble frames when closing a WebSock connection (#211)

## 1.0.0-pre.12 (12 Aug 2023)

### Fixes

* Bump ThousandIsland to 1.0.0-pre.7 to fix leaking file descriptors on
  `Plug.Conn.sendfile/5` calls (thanks @Hermanverschooten!)

## 1.0.0-pre.11 (11 Aug 2023)

### Changes

* **BREAKING CHANGE** Move `conn` value in telemetry events from measurements to metadata

### Enhancements

* Add `method`, `request_target` and `status` fields to telemetry metadata on HTTP stop events
* Improve RFC compliance regarding cache-related headers on deflated responses (#207, thanks @tanguilp!)
* Bump to Thousand Island `1.0.0-pre.6`
* Doc improvements (particularly around implementation notes)
* Typespec improvements (thanks @moogle19!)

## 1.0.0-pre.10 (28 Jun 2023)

### Enhancements

* Add support for `Plug.Conn.inform/3` on HTTP/1 connections (#180)
* Add support for h2c upgrades (#186, thanks @alisinabh!)
* Internal refactoring of HTTP/1 content-length encoded body reads (#184, #190,
  thanks @asakura & @moogle19!)

### Changes

* Bump Thousand Island to 1.0.0-pre.6 (gaining support for suspend/resume API)
* Drop Elixir 1.12 as a supported target (it should continue to work, but is no
  longer covered by CI)

### Fixes

* Fix crash when Plug used `Plug.Conn.get_peer_data/1` function on HTTP/1
  connections (#170, thanks @moogle19!)
* Fix port behaviour when connecting over unix socket (#176, thanks @asakura
  & @ibarchenkov!)

## 1.0.0-pre.9 (16 Jun 2023)

### Changes

* Use new ThousandIsland APIs for socket info (#167, thanks @asakura!)

### Fixes

* Handle nil connection close reason when closing a WebSocket

## 1.0.0-pre.8 (15 Jun 2023)

### Fixes

* Further improve logging on WebSocket upgrade errors (#149)

## 1.0.0-pre.7 (14 Jun 2023)

### Enhancements

* Refactor HTTP/1 read routines (#158 & #166, thanks @asakura!)
* Improve logging on WebSocket upgrade errors (#149)

### Changes

* Override any content-length headers that may have been set by Plug (#165)
* Send content-length on HTTP/2 responses where appropriate (#165)

### Fixes

* Send correct content-length header when sending deflated response (#151)
* Do not attempt to deflate if Plug sends a content-encoding header (#165)
* Improve corner case handling of content-length request header (#163, thanks
  @ryanwinchester!)
* Handle case where ThousandIsland returns error tuples on some helper routines
  (#162)

## 1.0.0-pre.6 (8 Jun 2023)

### Changes

* Always use the declaed scheme if declared in a request-line or `:scheme`
  pseudo-header (#159)
* Internal tidying (thanks @asakura!)

## 1.0.0-pre.5 (2 Jun 2023)

### Enhancements

* Total overhaul of typespecs throughout the library (thanks @asakura!)

## 1.0.0-pre.4 (23 May 2023)

### Enhancements

* Performance / correctness improvements to header length validation (#143,
  thanks @moogle19!)
* Performance improvements to host header port parsing (#145 & #147, thanks
  @ryanwinchester!)
* Improve WebSocket upgrade failure error messages to aid in diagnosis (#152)

### Changes

* Consolidate credo config (#146, thanks @ryanwinchester!)

### Fixes

* Fix error in suggested version dependencies during 1.0-pre series (#142,
  thanks @cvkmohan!)

## 1.0.0-pre.3 (3 May 2023)

### Enhancements

* Respect read timeout for HTTP/1 keepalives (#140)
* Support Websock 0.5.1, including support for optional `c:WebSock.terminate/2`
  (#131)

### Changes

* Use Req instead of Finch in tests (#137)
* Improve a few corner cases in tests (#136)

## 1.0.0-pre.2 (24 Apr 2023)

### Fixes

* Don't require transport_options to be a keyword list (#130, thanks @justinludwig!)

## 1.0.0-pre.1 (21 Apr 2023)

### Changes

* Update Thousand Island dependency to 1.0-pre

# Changelog for 0.7.x

## 0.7.7 (11 Apr 2023)

### Changes

* Bandit will now raise an error at startup if no plug is specified in config
  (thanks @moogle19!)

### Fixes

* Fix crash at startup when using `otp_app` option (thanks @moogle19!)
* Minor doc formatting fixes

## 0.7.6 (9 Apr 2023)

### Changes

* **BREAKING CHANGE** Rename top-level `options` field to `thousand_island_options`
* **BREAKING CHANGE** Rename `deflate_opts` to `deflate_options` where used
* Massive overhaul of documentation to use types where possible
* Bandit now uses a term of the form `{Bandit, ref()}` for `id` in our child spec
* Bumped to Thousand Island 0.6.7. `num_connections` is now 16384 by default

### Enhancements

* Added top level support for the following convenience parameters:
  * `port` can now be set at the top level of your configuration
  * `ip` can now be set at the top level of your configuration
  * `keyfile` and `certfile` can now be set at the top level of your configuration
* Transport options are now validated by `Plug.SSL.configure/1` when starting
  an HTTPS server
* Rely on Thousand Island to validate options specified in `thousand_island_options`. This should avoid cases like #125 in the future.

## 0.7.5 (4 Apr 2023)

### Changes

* Drop explicit support for Elixir 1.11 since we no longer test it in CI (should
  still work, just that it's now at-your-own-risk)
* Add logo to ex_doc and README

### Fixes

* Allow access to Thousand Island's underlying `shutdown_timeout` option
* Fix test errors that cropped up in OTP 26


## 0.7.4 (27 Mar 2023)

### Changes

* Calling `Plug.Conn` adapter functions for HTTP/2 based requests are no longer
  restricted to being called from the process which called `c:Plug.call/2`

### Enhancements

* Added `startup_log` to control whether / how Bandit logs the bound host & port
  at startup (Thanks @danschultzer)
* Improved logging when the configured port is in use at startup (Thanks
  @danschultzer)
* Update to Thousand Island 0.6.5

## 0.7.3 (20 Mar 2023)

### Enhancements

* Added advanced `handler_module` configuration option to `options`

### Fixes

* Support returning `x-gzip` as negotiated `content-encoding` (previously would
  negotiate a request for `x-gzip` as `gzip`)

## 0.7.2 (18 Mar 2023)

### Enhancements

* Added HTTP compression via 'Content-Encoding' negotiation, enabled by default.
  Configuration is available; see [Bandit
  docs](https://bandit.hexdocs.pm/Bandit.html#module-config-options) for details

### Changes

* Minor refactor of internal HTTP/2 plumbing. No user visible changes

## 0.7.1 (17 Mar 2023)

### Changes

* Update documentation & messaging to refer to RFC911x RFCs where appropriate
* Validate top-level config options at startup
* Revise Phoenix adapter to support new config options
* Doc updates

## 0.7.0 (17 Mar 2023)

### Enhancements

* Add configuration points for various parameters within the HTTP/1, HTTP/2 and
  WebSocket stacks. See [Bandit
  docs](https://bandit.hexdocs.pm/Bandit.html#module-config-options) for details

# Changelog for 0.6.x

## 0.6.11 (17 Mar 2023)

### Changes

* Modified telemetry event payloads to match the conventions espoused by
  `:telemetry.span/3`
* Default shutdown timeout is now 15s (up from 5s)

### Enhancements

* Update to Thosuand Island 0.6.4 (from 0.6.2)

## 0.6.10 (10 Mar 2023)

### Enhancements

* Support explicit setting of WebSocket close codes & reasons as added in WebSock
0.5.0

## 0.6.9 (20 Feb 2023)

### Enhancements

* Add comprehensive Telemetry support within Bandit, as documented in the
  `Bandit.Telemetry` module
* Update our ThousandIsland dependnecy to pull in Thousand Island's newly
  updated Telemetry support as documented in the `ThousandIsland.Telemetry`
  module
* Fix parsing of host / request headers which contain IPv6 addresses (#97).
  Thanks @derekkraan!

### Changes

* Use Plug's list of response code reason phrases (#96). Thanks @jclem!
* Minor doc updates

## 0.6.8 (31 Jan 2023)

### Changes

* Close WebSocket connections with a code of 1000 (instead of 1001) when
  shutting down the server (#89)
* Use 100 acceptor processes by default (instead of 10)
* Improvements to make WebSocket frame masking faster

## 0.6.7 (17 Jan 2023)

### Enhancements

* Remove logging entirely when client connections do not contain a valid protocol
* Refactor WebSocket support for about a 20% performance lift

### Bug Fixes

* Add `nodelay` option to test suite to fix artificially slow WebSocket perf tests

## 0.6.6 (11 Jan 2023)

### Enhancements

* Log useful message when a TLS connection is made to plaintext server (#74)

## 0.6.5 (10 Jan 2023)

### Enhancements

* Update Thousand Island to 0.5.15 (quiets logging in timeout cases)
* Quiet logging in when client connections do not contain a valid protocol
* Refactor HTTP/1 for about a 20% performance lift
* Add WebSocket support to CI benchmark workflow
* Doc updates

### Bug Fixes

* Allow multiple instances of Bandit to be started in the same node (#75)
* Improve error handling in HTTP/1 when protocol errors are encountered (#74)
