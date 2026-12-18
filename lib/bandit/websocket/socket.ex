defprotocol Bandit.WebSocket.Socket do
  @moduledoc false
  #
  # A protocol defining the low-level functionality of a WebSocket
  #

  @type t :: term()
  @type frame_type :: :text | :binary | :ping | :pong
  @type encoded_frame :: {frame_type :: frame_type(), data :: iodata(), compressed :: boolean()}
  @type send_frame_stats :: [
          send_binary_frame_bytes: non_neg_integer(),
          send_binary_frame_count: non_neg_integer(),
          send_ping_frame_bytes: non_neg_integer(),
          send_ping_frame_count: non_neg_integer(),
          send_pong_frame_bytes: non_neg_integer(),
          send_pong_frame_count: non_neg_integer(),
          send_text_frame_bytes: non_neg_integer(),
          send_text_frame_count: non_neg_integer()
        ]

  @spec send_frame(t(), {frame_type :: frame_type(), data :: iodata()}, boolean()) ::
          send_frame_stats()
  def send_frame(socket, data_and_frame_type, compressed)

  @spec send_frames(t(), [encoded_frame()]) :: send_frame_stats()
  def send_frames(socket, frames)

  @spec close(t(), code :: WebSock.close_detail()) :: :ok | {:error, :inet.posix()}
  def close(socket, code)
end

defimpl Bandit.WebSocket.Socket, for: ThousandIsland.Socket do
  @moduledoc false
  #
  # An implementation of Bandit.WebSocket.Socket for use with ThousandIsland.Socket instances
  #

  alias Bandit.WebSocket.Frame

  @spec send_frame(@for.t(), {frame_type :: @protocol.frame_type(), data :: iodata()}, boolean()) ::
          @protocol.send_frame_stats()
  def send_frame(socket, {:text, data}, compressed) do
    {iodata, length} = encode_frame(0x1, compressed, data)
    @for.send(socket, iodata)
    [send_text_frame_count: 1, send_text_frame_bytes: length]
  end

  def send_frame(socket, {:binary, data}, compressed) do
    {iodata, length} = encode_frame(0x2, compressed, data)
    @for.send(socket, iodata)
    [send_binary_frame_count: 1, send_binary_frame_bytes: length]
  end

  def send_frame(socket, {:ping, data}, false) do
    {iodata, length} = encode_frame(0x9, false, data)
    @for.send(socket, iodata)
    [send_ping_frame_count: 1, send_ping_frame_bytes: length]
  end

  def send_frame(socket, {:pong, data}, false) do
    {iodata, length} = encode_frame(0xA, false, data)
    @for.send(socket, iodata)
    [send_pong_frame_count: 1, send_pong_frame_bytes: length]
  end

  @spec send_frames(@for.t(), [@protocol.encoded_frame()]) :: @protocol.send_frame_stats()
  def send_frames(_socket, []), do: []

  def send_frames(socket, [{frame_type, data, compressed}]),
    do: send_frame(socket, {frame_type, data}, compressed)

  def send_frames(socket, frames) do
    {rev_iodata, stats} = encode_frames(frames, [], %{})
    @for.send(socket, :lists.reverse(rev_iodata))
    Map.to_list(stats)
  end

  @spec close(@for.t(), non_neg_integer() | {non_neg_integer(), binary()}) ::
          :ok | {:error, :inet.posix()}
  def close(socket, {code, detail}) when is_integer(code) do
    do_send_frame(socket, %Frame.ConnectionClose{code: code, reason: detail})
    @for.shutdown(socket, :write)
  end

  def close(socket, code) when is_integer(code) do
    do_send_frame(socket, %Frame.ConnectionClose{code: code})
    @for.shutdown(socket, :write)
  end

  defp encode_frames([], rev_iodata, stats), do: {rev_iodata, stats}

  defp encode_frames([{:text, data, compressed} | rest], rev_iodata, stats) do
    {iodata, length} = encode_frame(0x1, compressed, data)
    stats = add_stat(stats, :send_text_frame_count, :send_text_frame_bytes, length)
    encode_frames(rest, [iodata | rev_iodata], stats)
  end

  defp encode_frames([{:binary, data, compressed} | rest], rev_iodata, stats) do
    {iodata, length} = encode_frame(0x2, compressed, data)
    stats = add_stat(stats, :send_binary_frame_count, :send_binary_frame_bytes, length)
    encode_frames(rest, [iodata | rev_iodata], stats)
  end

  defp encode_frames([{:ping, data, false} | rest], rev_iodata, stats) do
    {iodata, length} = encode_frame(0x9, false, data)
    stats = add_stat(stats, :send_ping_frame_count, :send_ping_frame_bytes, length)
    encode_frames(rest, [iodata | rev_iodata], stats)
  end

  defp encode_frames([{:pong, data, false} | rest], rev_iodata, stats) do
    {iodata, length} = encode_frame(0xA, false, data)
    stats = add_stat(stats, :send_pong_frame_count, :send_pong_frame_bytes, length)
    encode_frames(rest, [iodata | rev_iodata], stats)
  end

  defp add_stat(stats, count_key, bytes_key, length) do
    stats
    |> Map.put(count_key, Map.get(stats, count_key, 0) + 1)
    |> Map.put(bytes_key, Map.get(stats, bytes_key, 0) + length)
  end

  # Encodes a complete (fin: true, unmasked) server frame and returns its wire iodata alongside
  # payload byte length in a single pass, avoiding struct allocation, protocol dispatch, and a
  # second IO.iodata_length/1 walk for telemetry metrics.
  defp encode_frame(opcode, compressed, data) do
    comp_bit = if compressed, do: 0x1, else: 0x0
    length = if is_binary(data), do: byte_size(data), else: IO.iodata_length(data)

    header =
      cond do
        length <= 125 -> <<1::1, comp_bit::1, 0::2, opcode::4, 0::1, length::7>>
        length <= 65_535 -> <<1::1, comp_bit::1, 0::2, opcode::4, 0::1, 126::7, length::16>>
        true -> <<1::1, comp_bit::1, 0::2, opcode::4, 0::1, 127::7, length::64>>
      end

    {[header, data], length}
  end

  @spec do_send_frame(@for.t(), Frame.frame()) ::
          :ok | {:error, :closed | :timeout | :inet.posix()}
  defp do_send_frame(socket, frame) do
    @for.send(socket, Frame.serialize(frame))
  end
end
