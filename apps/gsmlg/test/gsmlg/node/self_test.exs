defmodule GSMLG.Node.SelfTest do
  use ExUnit.Case, async: false

  alias GSMLG.Node.Self, as: NodeSelf

  setup do
    previous =
      Map.new([:node_identity_locked, :node_lifecycle_locked], fn key ->
        {key, Application.fetch_env(:gsmlg, key)}
      end)

    Application.delete_env(:gsmlg, :node_lifecycle_locked)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:gsmlg, key, value)
        {key, :error} -> Application.delete_env(:gsmlg, key)
      end)
    end)

    %{state: %{alive?: Node.alive?(), self: node(), pid: nil, restart?: true}}
  end

  test "standalone startup preserves identity and disables automatic node restart", %{
    state: state
  } do
    Application.put_env(:gsmlg, :node_identity_locked, true)
    identity = node()

    assert %{restart?: false, self: ^identity} = NodeSelf.node_start(state)
    assert node() == identity
  end

  test "standalone manual start is refused", %{state: state} do
    Application.put_env(:gsmlg, :node_identity_locked, true)

    assert {:reply, {:error, :identity_locked}, ^state} =
             NodeSelf.handle_call(:start, {self(), make_ref()}, state)
  end

  test "normal startup retains the existing distributed node behavior", %{state: state} do
    Application.delete_env(:gsmlg, :node_identity_locked)

    assert %{alive?: true, restart?: true} = NodeSelf.node_start(state)
    assert Node.alive?()
  end

  test "standalone manual stop and direct helpers cannot change the node identity", %{
    state: state
  } do
    Application.put_env(:gsmlg, :node_identity_locked, true)
    identity = node()

    assert {:reply, {:error, :identity_locked}, ^state} =
             NodeSelf.handle_call(:stop, {self(), make_ref()}, state)

    assert ^state = NodeSelf.node_stop(state)
    assert node() == identity
  end

  test "standalone cookie and peer mutation APIs are refused" do
    Application.put_env(:gsmlg, :node_identity_locked, true)
    cookie = Node.get_cookie()

    assert {:error, :identity_locked} = NodeSelf.set_cookie(:test_cookie)
    assert {:error, :identity_locked} = NodeSelf.connect(:peer@localhost)
    assert {:error, :identity_locked} = NodeSelf.disconnect(:peer@localhost)
    assert Node.get_cookie() == cookie
  end

  test "legacy node mutation callbacks cannot bypass the identity lock" do
    Application.put_env(:gsmlg, :node_identity_locked, true)
    from = {self(), make_ref()}
    state = %{nodes: [], alive?: Node.alive?(), self: node()}

    for action <- [{:start, :peer@localhost}, :stop] do
      assert {:reply, {:error, :identity_locked}, ^state} =
               GSMLG.Node.Distributed.handle_call(action, from, state)
    end

    for action <- [{:add, :peer@localhost}, {:remove, :peer@localhost}] do
      assert {:reply, {:error, :identity_locked}, ^state} =
               GSMLG.Node.Others.handle_call(action, from, state)
    end
  end

  test "named persistent dev nodes retain cookie control while lifecycle is protected", %{
    state: state
  } do
    Application.delete_env(:gsmlg, :node_identity_locked)
    Application.put_env(:gsmlg, :node_lifecycle_locked, true)
    identity = node()

    refute NodeSelf.identity_locked?()
    assert NodeSelf.lifecycle_locked?()
    assert NodeSelf.set_cookie(Node.get_cookie())

    assert {:reply, {:error, :identity_locked}, ^state} =
             NodeSelf.handle_call(:stop, {self(), make_ref()}, state)

    assert node() == identity
  end
end
