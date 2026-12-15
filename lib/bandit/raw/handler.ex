defmodule Bandit.Raw.Handler do
  @moduledoc false
  # Proxies a caller-supplied ThousandIsland.Handler for raw upgrades. The caller's handler is
  # switched to as the connection's handler by Bandit.DelegatingHandler, which routes every
  # callback through the handler state; this module carries the caller's handler and its state
  # within that state, so that the caller's handler sees an ordinary ThousandIsland.Handler
  # connection: it is initialized with the options it was upgraded with, and it owns whatever
  # state it returns thereafter

  use ThousandIsland.Handler

  @impl ThousandIsland.Handler
  def handle_connection(socket, state) do
    {handler_module, handler_opts} = state.upgrade_opts

    case handler_module.handle_connection(socket, handler_opts) do
      {:continue, handler_state} ->
        {:continue, delegate(state, handler_state)}

      {:continue, handler_state, timeout} ->
        {:continue, delegate(state, handler_state), timeout}

      {:close, handler_state} ->
        {:close, delegate(state, handler_state)}

      {:error, reason, handler_state} ->
        {:error, reason, delegate(state, handler_state)}

      other ->
        other
    end
  end

  @impl ThousandIsland.Handler
  def handle_data(data, socket, state) do
    {handler_module, _handler_opts} = state.upgrade_opts

    case handler_module.handle_data(data, socket, state.handler_state) do
      {:continue, handler_state} ->
        {:continue, delegate(state, handler_state)}

      {:continue, handler_state, timeout} ->
        {:continue, delegate(state, handler_state), timeout}

      {:close, handler_state} ->
        {:close, delegate(state, handler_state)}

      {:error, reason, handler_state} ->
        {:error, reason, delegate(state, handler_state)}

      other ->
        other
    end
  end

  @impl ThousandIsland.Handler
  def handle_close(socket, state) do
    {handler_module, _handler_opts} = state.upgrade_opts
    handler_module.handle_close(socket, state.handler_state)
  end

  @impl ThousandIsland.Handler
  def handle_error(error, socket, state) do
    {handler_module, _handler_opts} = state.upgrade_opts
    handler_module.handle_error(error, socket, state.handler_state)
  end

  @impl ThousandIsland.Handler
  def handle_shutdown(socket, state) do
    {handler_module, _handler_opts} = state.upgrade_opts
    handler_module.handle_shutdown(socket, state.handler_state)
  end

  @impl ThousandIsland.Handler
  def handle_timeout(socket, state) do
    {handler_module, _handler_opts} = state.upgrade_opts
    handler_module.handle_timeout(socket, state.handler_state)
  end

  @impl GenServer
  def handle_info(msg, {socket, state}) do
    {handler_module, _handler_opts} = state.upgrade_opts
    handler_module.handle_info(msg, {socket, state.handler_state}) |> rewrite_reply(socket, state)
  end

  @impl GenServer
  def handle_call(msg, from, {socket, state}) do
    {handler_module, _handler_opts} = state.upgrade_opts

    handler_module.handle_call(msg, from, {socket, state.handler_state})
    |> rewrite_reply(socket, state)
  end

  @impl GenServer
  def handle_cast(msg, {socket, state}) do
    {handler_module, _handler_opts} = state.upgrade_opts
    handler_module.handle_cast(msg, {socket, state.handler_state}) |> rewrite_reply(socket, state)
  end

  # A caller-supplied handler is a ThousandIsland.Handler, so the state slot of the replies of
  # its GenServer callbacks is in {socket, state} form. Rewrite that slot so that the caller's
  # state is carried within Bandit's state, which DelegatingHandler requires in order to route
  # subsequent callbacks
  defp rewrite_reply({:reply, reply, {_socket, handler_state}}, socket, state) do
    {:reply, reply, {socket, delegate(state, handler_state)}}
  end

  defp rewrite_reply({:noreply, {_socket, handler_state}}, socket, state) do
    {:noreply, {socket, delegate(state, handler_state)}}
  end

  defp rewrite_reply({:noreply, {_socket, handler_state}, timeout}, socket, state) do
    {:noreply, {socket, delegate(state, handler_state)}, timeout}
  end

  defp rewrite_reply({:stop, reason, {_socket, handler_state}}, socket, state) do
    {:stop, reason, {socket, delegate(state, handler_state)}}
  end

  defp rewrite_reply({:stop, reason, reply, {_socket, handler_state}}, socket, state) do
    {:stop, reason, reply, {socket, delegate(state, handler_state)}}
  end

  defp rewrite_reply(other, _socket, _state), do: other

  # The caller's state is carried alongside Bandit's own handler state, which DelegatingHandler
  # requires to route subsequent callbacks; Map.put rather than the map update syntax because the
  # key is absent until the first callback returns
  defp delegate(state, handler_state), do: Map.put(state, :handler_state, handler_state)
end
