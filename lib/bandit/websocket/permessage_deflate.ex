defmodule Bandit.WebSocket.PerMessageDeflate do
  @moduledoc false
  # Support for per-message deflate extension, per RFC7692§7

  @typedoc "Encapsulates the state of a WebSocket permessage-deflate context"
  @type t :: %__MODULE__{
          server_no_context_takeover: boolean(),
          client_no_context_takeover: boolean(),
          server_max_window_bits: 8..15,
          client_max_window_bits: 8..15,
          inflate_context: :zlib.zstream(),
          deflate_context: :zlib.zstream(),
          max_inflate_ratio: integer()
        }

  defstruct server_no_context_takeover: false,
            client_no_context_takeover: false,
            server_max_window_bits: 15,
            client_max_window_bits: 15,
            inflate_context: nil,
            deflate_context: nil,
            max_inflate_ratio: nil

  # The four extension parameters defined by RFC7692§7. Note that max_inflate_ratio is a
  # Bandit-internal option (sourced from server config in init/2), NOT a wire parameter:
  # including it here would both accept it in client offers and echo it back in the
  # handshake response, and RFC7692§7 forbids a server from including parameters not
  # defined for the extension
  @valid_params ~w[server_no_context_takeover client_no_context_takeover server_max_window_bits client_max_window_bits]

  def negotiate(requested_extensions, opts) do
    :proplists.get_all_values("permessage-deflate", requested_extensions)
    |> Enum.find_value(&do_negotiate/1)
    |> case do
      nil -> {nil, []}
      params -> {init(params, opts), "permessage-deflate": params}
    end
  end

  defp do_negotiate(params) do
    with params <- normalize_params(params),
         true <- validate_params(params) do
      resolve_params(params)
    else
      _ -> nil
    end
  end

  defp normalize_params(params) do
    params
    |> Enum.map(fn
      {"server_max_window_bits", true} -> {"server_max_window_bits", true}
      {"server_max_window_bits", value} -> {"server_max_window_bits", parse(value)}
      {"client_max_window_bits", true} -> {"client_max_window_bits", 15}
      {"client_max_window_bits", value} -> {"client_max_window_bits", parse(value)}
      value -> value
    end)
  end

  # A value that is not entirely an integer is left as it is, so that validate_params/1 declines
  # the offer rather than this crashing on it
  defp parse(value) do
    case Integer.parse(value) do
      {int_value, ""} -> int_value
      _ -> value
    end
  end

  defp validate_params(params) do
    no_invalid_params = params |> :proplists.split(@valid_params) |> elem(1) == []
    no_repeat_params = params |> :proplists.get_keys() |> length() == length(params)

    no_invalid_values =
      :proplists.get_value("server_no_context_takeover", params) in [:undefined, true] &&
        :proplists.get_value("client_no_context_takeover", params) in [:undefined, true] &&
        :proplists.get_value("server_max_window_bits", params, 15) in 8..15 &&
        :proplists.get_value("client_max_window_bits", params, 15) in 8..15

    no_invalid_params && no_repeat_params && no_invalid_values
  end

  # This is where we finally determine which parameters to accept. Note that we don't convert to
  # atoms until this stage to avoid potential atom exhaustion
  defp resolve_params(params) do
    @valid_params
    |> Enum.flat_map(fn param_name ->
      case :proplists.get_value(param_name, params) do
        :undefined -> []
        param -> [{String.to_existing_atom(param_name), param}]
      end
    end)
  end

  defp init(params, opts) do
    instance = struct(__MODULE__, params)
    inflate_context = :zlib.open()
    :ok = :zlib.inflateInit(inflate_context, fix_bits(-instance.client_max_window_bits))

    deflate_context = :zlib.open()
    deflate_opts = Keyword.get(opts, :deflate_options, [])

    :ok =
      :zlib.deflateInit(
        deflate_context,
        Keyword.get(deflate_opts, :level, :default),
        :deflated,
        fix_bits(-instance.server_max_window_bits),
        Keyword.get(deflate_opts, :mem_level, 8),
        Keyword.get(deflate_opts, :strategy, :default)
      )

    max_inflate_ratio = Keyword.get(opts, :max_inflate_ratio, 25)

    %{
      instance
      | inflate_context: inflate_context,
        deflate_context: deflate_context,
        max_inflate_ratio: max_inflate_ratio
    }
  end

  # https://www.erlang.org/doc/man/zlib.html#deflateInit-6
  defp fix_bits(-8), do: -9
  defp fix_bits(other), do: other

  # Note that we pass back the context to the caller even though it is unmodified locally

  def inflate(data, context, max_inflate_size \\ 0)

  def inflate(data, %__MODULE__{} = context, max_inflate_size) do
    ratio_budget = byte_size(data) * context.max_inflate_ratio

    size_budget =
      case max_inflate_size do
        limit when is_integer(limit) and limit > 0 -> limit
        _ -> :infinity
      end

    safe_inflate(
      context.inflate_context,
      :zlib.safeInflate(context.inflate_context, <<data::binary, 0x00, 0x00, 0xFF, 0xFF>>),
      [],
      ratio_budget,
      size_budget
    )
    |> case do
      {:ok, inflated_iodata, inflate_context} ->
        if context.client_no_context_takeover, do: :zlib.inflateReset(context.inflate_context)
        {:ok, IO.iodata_to_binary(inflated_iodata), %{context | inflate_context: inflate_context}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, "Error encountered #{inspect(e)}"}
  end

  def inflate(_data, nil, _max_inflate_size), do: {:error, :no_compress}

  defp safe_inflate(
         inflate_context,
         {:continue, deflated},
         buffer,
         ratio_remaining,
         size_remaining
       )
       when ratio_remaining > 0 do
    chunk_size = IO.iodata_length(deflated)

    case subtract_size(size_remaining, chunk_size) do
      {:ok, next_size_remaining} ->
        safe_inflate(
          inflate_context,
          :zlib.safeInflate(inflate_context, <<>>),
          [buffer | deflated],
          ratio_remaining - chunk_size,
          next_size_remaining
        )

      :exceeded ->
        {:error, :too_much_inflation}
    end
  end

  defp safe_inflate(
         _inflate_context,
         {:continue, _deflated},
         _buffer,
         ratio_remaining,
         _size_remaining
       )
       when ratio_remaining <= 0 do
    {:error, :too_much_inflation}
  end

  defp safe_inflate(
         inflate_context,
         {:finished, deflated},
         buffer,
         _ratio_remaining,
         size_remaining
       ) do
    case subtract_size(size_remaining, IO.iodata_length(deflated)) do
      {:ok, _remaining} -> {:ok, [buffer | deflated], inflate_context}
      :exceeded -> {:error, :too_much_inflation}
    end
  end

  defp subtract_size(:infinity, _chunk_size), do: {:ok, :infinity}

  defp subtract_size(remaining, chunk_size) when remaining - chunk_size >= 0,
    do: {:ok, remaining - chunk_size}

  defp subtract_size(_remaining, _chunk_size), do: :exceeded

  def deflate(data, %__MODULE__{} = context) do
    deflated_data =
      context.deflate_context
      |> :zlib.deflate(data, :sync)
      |> IO.iodata_to_binary()

    deflated_size = byte_size(deflated_data) - 4

    deflated_data =
      case deflated_data do
        <<deflated_data::binary-size(^deflated_size), 0x00, 0x00, 0xFF, 0xFF>> -> deflated_data
        deflated -> deflated
      end

    if context.server_no_context_takeover, do: :zlib.deflateReset(context.deflate_context)
    {:ok, deflated_data, context}
  rescue
    e -> {:error, "Error encountered #{inspect(e)}"}
  end

  def deflate(_data, nil), do: {:error, :no_compress}

  def close(%__MODULE__{} = context) do
    :zlib.close(context.inflate_context)
    :zlib.close(context.deflate_context)
  end
end
