defmodule Bandit.PrimitiveOps.WebSocket do
  @moduledoc """
  WebSocket primitive operations behaviour and default implementation
  """

  @doc """
  WebSocket masking according to [RFC6455§5.3](https://www.rfc-editor.org/rfc/rfc6455#section-5.3)
  """
  @callback ws_mask(payload :: binary(), mask :: integer()) :: binary()

  @behaviour __MODULE__

  import Bitwise

  # Note that masking is an involution, so we don't need a separate unmask function
  @impl true
  def ws_mask(payload, 0) when is_binary(payload), do: payload

  def ws_mask(payload, mask)
      when is_binary(payload) and is_integer(mask) and mask >= 0x00000000 and mask <= 0xFFFFFFFF do
    case byte_size(payload) do
      size when size < 128 ->
        mask_small(payload, mask)

      size ->
        rem_len = rem(size, 32)

        if rem_len == 0 do
          mask_chunks(payload, mask)
        else
          main_len = size - rem_len
          <<main::binary-size(^main_len), rest::binary>> = payload
          <<mask_chunks(main, mask)::binary, mask_small(rest, mask)::binary>>
        end
    end
  end

  # A binary comprehension compiles to BEAM's `private_append` binary construction,
  # avoiding the general append check overhead of passing an accumulator across clauses.
  defp mask_chunks(bin, mask) do
    for <<a::32, b::32, c::32, d::32, e::32, f::32, g::32, h::32 <- bin>>, into: <<>> do
      <<bxor(a, mask)::32, bxor(b, mask)::32, bxor(c, mask)::32, bxor(d, mask)::32,
        bxor(e, mask)::32, bxor(f, mask)::32, bxor(g, mask)::32, bxor(h, mask)::32>>
    end
  end

  # Body-recursive binary construction allocates a right-sized heap binary for <= 64B
  # payloads (instead of a 256-byte off-heap refc binary) and avoids comprehension setup
  # overhead for payloads under 128B.
  defp mask_small(
         <<a::32, b::32, c::32, d::32, e::32, f::32, g::32, h::32, rest::binary>>,
         mask
       ) do
    <<bxor(a, mask)::32, bxor(b, mask)::32, bxor(c, mask)::32, bxor(d, mask)::32,
      bxor(e, mask)::32, bxor(f, mask)::32, bxor(g, mask)::32, bxor(h, mask)::32,
      mask_small(rest, mask)::binary>>
  end

  defp mask_small(<<a::32, b::32, c::32, d::32, rest::binary>>, mask) do
    <<bxor(a, mask)::32, bxor(b, mask)::32, bxor(c, mask)::32, bxor(d, mask)::32,
      mask_small(rest, mask)::binary>>
  end

  defp mask_small(<<h::32, rest::binary>>, mask) do
    <<bxor(h, mask)::32, mask_small(rest, mask)::binary>>
  end

  defp mask_small(<<h::24>>, mask), do: <<bxor(h, bsr(mask, 8))::24>>
  defp mask_small(<<h::16>>, mask), do: <<bxor(h, bsr(mask, 16))::16>>
  defp mask_small(<<h::8>>, mask), do: <<bxor(h, bsr(mask, 24))::8>>
  defp mask_small(<<>>, _mask), do: <<>>
end
