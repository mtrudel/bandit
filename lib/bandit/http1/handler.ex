defmodule Bandit.HTTP1.Handler do
  @moduledoc false
  # An HTTP 1.0 & 1.1 Thousand Island Handler

  use ThousandIsland.Handler

  @impl ThousandIsland.Handler
  def handle_connection(socket, state) do
    {:continue, Map.put(state, :conn_data, Bandit.SocketHelpers.conn_data(socket))}
  end

  @impl ThousandIsland.Handler
  def handle_data(data, socket, state) do
    transport = %Bandit.HTTP1.Socket{
      socket: socket,
      buffer: data,
      opts: state.opts,
      close_after_response: request_limit_reached?(state)
    }

    connection_span = ThousandIsland.Socket.telemetry_span(socket)

    case Bandit.Pipeline.run(
           transport,
           state.plug,
           connection_span,
           state.conn_data,
           state.opts
         ) do
      {:ok, transport} ->
        maybe_keepalive(transport, state)

      {:error, _reason} ->
        {:close, state}

      {:upgrade, _transport, :websocket, opts} ->
        do_websocket_upgrade(opts, state)

      {:upgrade, transport, :raw, {handler_module, handler_opts}} ->
        do_raw_upgrade(transport, handler_module, handler_opts, state)
    end
  end

  defp maybe_keepalive(transport, state) do
    # Sent notifications belong to the completed request, not the next request
    # (which may already be buffered and processed without returning to the mailbox).
    discard_sent_notifications()

    if !transport.close_after_response && transport.keepalive do
      if Keyword.get(state.opts.http_1, :clear_process_dict, true), do: clear_process_dict()
      requests_processed = Map.get(state, :requests_processed, 0) + 1
      gc_every_n_requests = Keyword.get(state.opts.http_1, :gc_every_n_keepalive_requests, 5)
      if rem(requests_processed, gc_every_n_requests) == 0, do: :erlang.garbage_collect()

      state = Map.put(state, :requests_processed, requests_processed)

      # We have bytes that we've read but haven't yet processed, tail call handle_data to start
      # reading the next request
      if Bandit.SocketHelpers.iodata_empty?(transport.buffer) do
        {:continue, state}
      else
        handle_data(transport.buffer, transport.socket, state)
      end
    else
      {:close, state}
    end
  end

  defp discard_sent_notifications do
    receive do
      {:plug_conn, :sent} -> discard_sent_notifications()
    after
      0 -> :ok
    end
  end

  defp request_limit_reached?(state) do
    requests_processed = Map.get(state, :requests_processed, 0) + 1
    request_limit = Keyword.get(state.opts.http_1, :max_requests, 0)
    request_limit != 0 && requests_processed >= request_limit
  end

  defp clear_process_dict do
    Process.get_keys()
    |> Enum.each(
      &if &1 not in ~w[$ancestors $initial_call $process_label]a, do: Process.delete(&1)
    )
  end

  defp do_websocket_upgrade(upgrade_opts, state) do
    :erlang.garbage_collect()
    {:switch, Bandit.WebSocket.Handler, Map.put(state, :upgrade_opts, upgrade_opts)}
  end

  # Hand the connection off to a caller-supplied ThousandIsland.Handler, via Bandit.Raw.Handler,
  # which carries the caller's handler and its options within Bandit's handler state, as a
  # WebSocket upgrade does. The options are the ones the plug passed to upgrade_adapter/3. Any
  # bytes that were already read past the end of the request are delivered to the new handler
  # before anything read from the socket afterwards, so that pipelined data is neither lost nor
  # reordered. Keepalive processing does not run: the connection is no longer an HTTP connection
  defp do_raw_upgrade(transport, handler_module, handler_opts, state) do
    # Sent notifications belong to the completed request, not the upgraded connection
    discard_sent_notifications()
    :erlang.garbage_collect()

    state = Map.put(state, :upgrade_opts, {handler_module, handler_opts})

    if Bandit.SocketHelpers.iodata_empty?(transport.buffer) do
      {:switch, Bandit.Raw.Handler, state}
    else
      {:switch, Bandit.Raw.Handler, IO.iodata_to_binary(transport.buffer), state}
    end
  end

  def handle_info({:plug_conn, :sent}, {socket, state}), do: {:noreply, {socket, state}}

  def handle_info({:EXIT, _pid, :normal}, {socket, state}), do: {:noreply, {socket, state}}

  def handle_info(msg, {socket, state}) do
    if Keyword.get(state.opts.http_1, :log_unknown_messages, false), do: log_no_handle_info(msg)
    {:noreply, {socket, state}}
  end

  defp log_no_handle_info(msg) do
    # Copied verbatim from lib/elixir/lib/gen_server.ex
    proc =
      case Process.info(self(), :registered_name) do
        {_, []} -> self()
        {_, name} -> name
      end

    :logger.error(
      %{
        label: {GenServer, :no_handle_info},
        report: %{
          module: __MODULE__,
          message: msg,
          name: proc
        }
      },
      %{
        domain: [:otp, :elixir],
        error_logger: %{tag: :error_msg},
        report_cb: &GenServer.format_report/1
      }
    )
  end
end
