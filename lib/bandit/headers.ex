defmodule Bandit.Headers do
  @moduledoc false
  # Conveniences for dealing with headers.

  @spec is_port_number(integer()) :: Macro.t()
  defguardp is_port_number(port) when Bitwise.band(port, 0xFFFF) === port

  # The most significant digits accepted in a port or a content-length. These are above the
  # largest value either can usefully hold, and they keep conversion cheap (see parse_integer/2)
  @max_port_digits 5
  @max_content_length_digits 19

  # RFC9110§5.5 defines field values in terms of VCHAR (0x21-0x7e), obs-text
  # (0x80-0xff), and internal SP / HTAB. All other control bytes and DEL are
  # outside the field-value grammar. HTTP/2 applies the additional edge-whitespace
  # prohibition from RFC9113§8.2.1 in its field-section validator.
  @spec field_value_valid?(binary()) :: boolean()
  def field_value_valid?(<<>>), do: true

  def field_value_valid?(<<char, rest::binary>>)
      when char == 0x09 or char in 0x20..0x7E or char in 0x80..0xFF,
      do: field_value_valid?(rest)

  def field_value_valid?(_value), do: false

  # RFC9110§5.6.2: tchar = "!" / "#" / "$" / "%" / "&" / "'" / "*" / "+" / "-" / "." /
  # "^" / "_" / "`" / "|" / "~" / DIGIT / ALPHA
  @spec is_tchar(integer()) :: Macro.t()
  defguard is_tchar(char)
           when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or
                  char in ~c"!#$%&'*+-.^_`|~"

  # RFC9110§5.6.2: token = 1*tchar
  @spec token?(binary()) :: boolean()
  def token?(<<char>>) when is_tchar(char), do: true
  def token?(<<char, rest::binary>>) when is_tchar(char), do: token?(rest)
  def token?(_value), do: false

  # RFC9112§3.2 - the request-target may not contain CTLs or whitespace. Shared by the HTTP/1
  # request line and the HTTP/2 :path pseudo header. Non-ASCII bytes are accepted
  @spec request_line_component_valid?(term()) :: boolean()
  def request_line_component_valid?(<<>>), do: true

  def request_line_component_valid?(<<char, rest::binary>>) when char > 0x20 and char != 0x7F,
    do: request_line_component_valid?(rest)

  def request_line_component_valid?(<<_char, _rest::binary>>), do: false

  # Request line components which are not binaries (ports, the :* path) cannot contain bytes
  def request_line_component_valid?(_component), do: true

  @spec get_header(Plug.Conn.headers(), header :: binary()) :: binary() | nil
  def get_header(headers, header) do
    case List.keyfind(headers, header, 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  # A number of headers (Connection, Vary, Cache-Control, ...) are defined as a comma-separated
  # list of case-insensitive tokens (RFC9110§5.6.1), and field names are themselves
  # case-insensitive (RFC9110§5.1). These two helpers centralize that "is this token present"
  # check so each caller doesn't reimplement its own (subtly different) parsing.

  @doc """
  Returns whether `token` (expected to already be lowercase) appears as a comma-separated member
  of `header_value`, compared case-insensitively. `header_value` may be `nil`, in which case this
  always returns `false`.
  """
  @spec token_list_member?(header_value :: binary() | nil, token :: binary()) :: boolean()
  def token_list_member?(nil, _token), do: false
  def token_list_member?(_header_value, ""), do: false

  def token_list_member?(header_value, token) do
    match_token_list(header_value, token, byte_size(token))
  end

  defp match_token_list(<<char, rest::binary>>, token, token_len) when char in [?\s, ?\t, ?,],
    do: match_token_list(rest, token, token_len)

  defp match_token_list(<<>>, _token, _token_len), do: false

  defp match_token_list(rest, token, token_len),
    do: match_token_prefix(rest, token, 0, token_len)

  defp match_token_prefix(<<c1, rest::binary>>, token, pos, token_len) do
    c2 = :binary.at(token, pos)

    cond do
      c1 == c2 or (c1 >= ?A and c1 <= ?Z and c1 + 32 == c2) ->
        if pos + 1 == token_len do
          match_token_end(rest, token, token_len)
        else
          match_token_prefix(rest, token, pos + 1, token_len)
        end

      c1 == ?, ->
        match_token_list(rest, token, token_len)

      true ->
        skip_to_comma(rest, token, token_len)
    end
  end

  defp match_token_prefix(<<>>, _token, _pos, _token_len), do: false

  defp match_token_end(<<>>, _token, _token_len), do: true
  defp match_token_end(<<?,, _::binary>>, _token, _token_len), do: true

  defp match_token_end(<<char, rest::binary>>, token, token_len) when char in [?\s, ?\t],
    do: match_token_end(rest, token, token_len)

  defp match_token_end(<<_, rest::binary>>, token, token_len),
    do: skip_to_comma(rest, token, token_len)

  defp skip_to_comma(<<?,, rest::binary>>, token, token_len),
    do: match_token_list(rest, token, token_len)

  defp skip_to_comma(<<_, rest::binary>>, token, token_len),
    do: skip_to_comma(rest, token, token_len)

  defp skip_to_comma(<<>>, _token, _token_len), do: false

  @doc """
  Returns whether any header named `header` (matched case-insensitively, and scanning every
  instance if the header appears more than once) contains `token` (expected to already be
  lowercase) as a comma-separated member of its value.
  """
  @spec header_contains_token?(Plug.Conn.headers(), header :: binary(), token :: binary()) ::
          boolean()
  def header_contains_token?([], _header, _token), do: false

  def header_contains_token?([{name, value} | rest], header, token) do
    if ascii_iequal_lower?(name, header) and token_list_member?(value, token) do
      true
    else
      header_contains_token?(rest, header, token)
    end
  end

  @spec ascii_iequal_lower?(binary(), binary()) :: boolean()
  defp ascii_iequal_lower?(a, b) when a == b, do: true

  defp ascii_iequal_lower?(a, b) when byte_size(a) == byte_size(b),
    do: do_ascii_iequal_lower?(a, b, 0)

  defp ascii_iequal_lower?(_a, _b), do: false

  defp do_ascii_iequal_lower?(<<>>, _b, _pos), do: true

  defp do_ascii_iequal_lower?(<<c1, rest::binary>>, b, pos) do
    c2 = :binary.at(b, pos)

    if c1 == c2 or (c1 >= ?A and c1 <= ?Z and c1 + 32 == c2) do
      do_ascii_iequal_lower?(rest, b, pos + 1)
    else
      false
    end
  end

  # Host is special-cased (rather than using get_header/2) because, per RFC9112§3.2 /
  # RFC9110§7.2, a request MUST be rejected if it contains more than one host header,
  # even if the values are identical (unlike content-length, which tolerates duplicates
  # if they agree).
  @spec get_host_header(Plug.Conn.headers()) :: {:ok, binary() | nil} | {:error, String.t()}
  def get_host_header(headers) do
    case find_unique_header(headers, "host", nil) do
      :duplicate -> {:error, "multiple host headers (RFC9112§3.2, RFC9110§7.2)"}
      value -> {:ok, value}
    end
  end

  # Transfer-encoding is special-cased for the same reason content-length is:
  # it determines message framing, so resolving it with get_header/2 (which
  # returns the first match and ignores the rest) lets a request whose framing
  # is ambiguous be read as though it were not. Per RFC9112§6.1 repeated
  # transfer-encoding headers combine into one comma-separated value, and
  # RFC9112§6.3 requires rejecting a request whose final encoding is not
  # chunked. Since the only encoding accepted here is a bare 'chunked', any
  # repetition is either unsupported or has chunked in a non-final position,
  # and can be rejected outright.
  @spec get_transfer_encoding(Plug.Conn.headers()) ::
          {:ok, binary() | nil} | {:error, String.t()}
  def get_transfer_encoding(headers) do
    case find_unique_header(headers, "transfer-encoding", nil) do
      :duplicate -> {:error, "multiple transfer-encoding headers (RFC9112§6.1, RFC9112§6.3)"}
      value -> {:ok, value}
    end
  end

  defp find_unique_header([], _target, found), do: found

  defp find_unique_header([{target, value} | rest], target, nil),
    do: find_unique_header(rest, target, value)

  defp find_unique_header([{target, _value} | _rest], target, _found), do: :duplicate
  defp find_unique_header([_ | rest], target, found), do: find_unique_header(rest, target, found)

  # RFC9110§7.2 defines Host as uri-host [ ":" port ], importing uri-host from
  # RFC3986§3.2.2. Bracketed hosts therefore have to be IPv6 or IPvFuture literals, while
  # unbracketed hosts have to match reg-name (IPv4 addresses are also valid reg-names).
  @spec parse_hostlike_header!(host_header :: binary()) ::
          {Plug.Conn.host(), nil | Plug.Conn.port_number()}
  def parse_hostlike_header!("[" <> rest) do
    case :binary.split(rest, "]") do
      [literal, suffix] ->
        if valid_ip_literal?(literal) do
          {"[" <> literal <> "]", parse_port_suffix!(suffix)}
        else
          raise Bandit.HTTPError, "Header contains invalid host"
        end

      _ ->
        raise Bandit.HTTPError, "Header contains invalid host"
    end
  end

  def parse_hostlike_header!(host_header) do
    case scan_reg_name_and_port!(host_header, 0) do
      :ok -> {host_header, nil}
      {:port, offset, port} -> {binary_part(host_header, 0, offset), port}
    end
  end

  defp scan_reg_name_and_port!(<<>>, _offset), do: :ok
  defp scan_reg_name_and_port!(<<?:>>, offset), do: {:port, offset, nil}

  defp scan_reg_name_and_port!(<<?:, port::binary>>, offset) do
    case parse_integer(port, @max_port_digits) do
      {port_num, ""} when is_port_number(port_num) ->
        {:port, offset, port_num}

      {_, rest} ->
        if has_colon?(rest) do
          raise Bandit.HTTPError, "Header contains invalid host"
        else
          raise Bandit.HTTPError, "Header contains invalid port"
        end

      :error ->
        if has_colon?(port) do
          raise Bandit.HTTPError, "Header contains invalid host"
        else
          raise Bandit.HTTPError, "Header contains invalid port"
        end
    end
  end

  defp scan_reg_name_and_port!(<<"%", first, second, rest::binary>>, offset)
       when (first in ?0..?9 or first in ?a..?f or first in ?A..?F) and
              (second in ?0..?9 or second in ?a..?f or second in ?A..?F),
       do: scan_reg_name_and_port!(rest, offset + 3)

  defp scan_reg_name_and_port!(<<char, rest::binary>>, offset)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or
              char in ~c"-._~!$&'()*+,;=",
       do: scan_reg_name_and_port!(rest, offset + 1)

  defp scan_reg_name_and_port!(_rest, _offset),
    do: raise(Bandit.HTTPError, "Header contains invalid host")

  defp has_colon?(<<?:, _::binary>>), do: true
  defp has_colon?(<<_, rest::binary>>), do: has_colon?(rest)
  defp has_colon?(<<>>), do: false

  defp parse_port_suffix!(""), do: nil
  defp parse_port_suffix!(":" <> port), do: parse_port!(port)
  defp parse_port_suffix!(_suffix), do: raise(Bandit.HTTPError, "Header contains invalid host")

  # RFC3986§3.2.3 permits an empty port. HTTP and HTTPS assign the scheme's default in that
  # case; callers that require an explicit port (such as CONNECT) enforce that separately.
  defp parse_port!(""), do: nil

  defp parse_port!(port) do
    case parse_integer(port, @max_port_digits) do
      {port, ""} when is_port_number(port) -> port
      _ -> raise Bandit.HTTPError, "Header contains invalid port"
    end
  end

  defp valid_ip_literal?(literal) do
    case :inet.parse_ipv6_address(:binary.bin_to_list(literal)) do
      {:ok, _address} -> true
      {:error, _reason} -> valid_ipvfuture?(literal)
    end
  end

  defp valid_ipvfuture?(<<prefix, rest::binary>>) when prefix in [?v, ?V] do
    case :binary.split(rest, ".") do
      [version, address] when byte_size(version) > 0 and byte_size(address) > 0 ->
        all_hexdigits?(version) and valid_ipvfuture_address?(address)

      _ ->
        false
    end
  end

  defp valid_ipvfuture?(_literal), do: false

  defp all_hexdigits?(<<>>), do: true

  defp all_hexdigits?(<<char, rest::binary>>)
       when char in ?0..?9 or char in ?a..?f or char in ?A..?F,
       do: all_hexdigits?(rest)

  defp all_hexdigits?(_value), do: false

  defp valid_ipvfuture_address?(<<>>), do: true

  defp valid_ipvfuture_address?(<<char, rest::binary>>)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or
              char in ~c"-._~!$&'()*+,;=:",
       do: valid_ipvfuture_address?(rest)

  defp valid_ipvfuture_address?(_address), do: false

  @spec get_content_length(Plug.Conn.headers()) ::
          {:ok, nil | non_neg_integer()} | {:error, String.t()}
  def get_content_length(headers) do
    # We need to special case this because we don't accept multiple content-length headers
    case find_unique_header(headers, "content-length", nil) do
      nil -> {:ok, nil}
      :duplicate -> {:error, "invalid content-length header (RFC9112§6.3)"}
      value -> parse_content_length(value)
    end
  end

  @spec parse_content_length(binary()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  defp parse_content_length(value) do
    case parse_integer(value, @max_content_length_digits) do
      {length, ""} ->
        {:ok, length}

      {length, _rest} ->
        if value |> Plug.Conn.Utils.list() |> Enum.all?(&(&1 == Integer.to_string(length))),
          do: {:ok, length},
          else: {:error, "invalid content-length header (RFC9112§6.3.5)"}

      :error ->
        {:error, "invalid content-length header (RFC9112§6.3.5)"}
    end
  end

  # Parses a non-negative integer from the start of a string. Returns the parsed value and the
  # remaining string as a tuple like `{123, ""}`, or `:error`. Leading zeros are skipped, and a
  # value with more than `max_digits` significant digits is an error: building an integer one
  # digit at a time allocates a new bignum at each step, so an unbounded run of digits takes
  # quadratic time to convert (GHSA-29cr-8477-rg6r)
  @spec parse_integer(String.t(), pos_integer()) ::
          {non_neg_integer(), rest :: String.t()} | :error
  defp parse_integer(<<digit::8, _rest::binary>> = value, max_digits)
       when digit >= ?0 and digit <= ?9 do
    value |> skip_leading_zeros() |> parse_digits(0, max_digits)
  end

  defp parse_integer(_, _max_digits), do: :error

  defp skip_leading_zeros(<<?0, rest::binary>>), do: skip_leading_zeros(rest)
  defp skip_leading_zeros(rest), do: rest

  @spec parse_digits(String.t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), String.t()} | :error
  defp parse_digits(<<digit::8, _rest::binary>>, _total, 0) when digit >= ?0 and digit <= ?9,
    do: :error

  defp parse_digits(<<digit::8, rest::binary>>, total, digits_left)
       when digit >= ?0 and digit <= ?9 do
    parse_digits(rest, total * 10 + digit - ?0, digits_left - 1)
  end

  defp parse_digits(rest, total, _digits_left), do: {total, rest}

  @spec add_content_length(
          headers :: Plug.Conn.headers(),
          length :: non_neg_integer(),
          status :: Plug.Conn.int_status(),
          method :: Plug.Conn.method()
        ) ::
          Plug.Conn.headers()

  # Per RFC9110§8.6, we use the following logic:
  #
  # * If the response is 1xx or 204, content-length is NEVER sent
  # * If the response is 304 or the method is HEAD AND the body length is zero, respect any
  #   content-length header the plug may have set on the assumption that it knows what it would
  #   have sent
  # * For all other responses, use the length of the provided response body as the content-length,
  #   overwriting any content-length the plug may have set
  def add_content_length(headers, _length, status, _method)
      when status in 100..199 or status == 204 do
    drop_content_length(headers)
  end

  def add_content_length(headers, 0, status, method) when status == 304 or method == "HEAD" do
    headers
  end

  def add_content_length(headers, length, _status, _method) do
    [{"content-length", Integer.to_string(length)} | drop_content_length(headers)]
  end

  @spec drop_content_length(Plug.Conn.headers()) :: Plug.Conn.headers()
  defp drop_content_length(headers) do
    if List.keymember?(headers, "content-length", 0) do
      do_drop_content_length(headers)
    else
      headers
    end
  end

  defp do_drop_content_length([]), do: []
  defp do_drop_content_length([{"content-length", _} | rest]), do: do_drop_content_length(rest)
  defp do_drop_content_length([header | rest]), do: [header | do_drop_content_length(rest)]
end
