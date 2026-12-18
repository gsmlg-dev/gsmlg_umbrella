defmodule GSMLG.GaoKnowledge.SyncTestRouter do
  @moduledoc false
  use Plug.Builder

  plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
  plug(:endpoint)
  plug(GSMLG.AdminWeb.Router)

  defp endpoint(conn, _),
    do: Plug.Conn.put_private(conn, :phoenix_endpoint, GSMLG.AdminWeb.Endpoint)
end

defmodule GSMLG.GaoKnowledge.TestReplica do
  @moduledoc "A test-only offline replica using the HTTP API and a separate, scoped S3 principal."
  import ExUnit.Assertions
  alias ExStorageService.IAM
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.GaoKnowledge.Bundle

  def new(ctx, port) do
    name = "replica-" <> Ecto.UUID.generate()
    user = GSMLG.AccountsFixtures.user_fixture(%{username: name, email: name <> "@test"})
    id = ctx.source.id
    claims = %{"gao_knowledge_bundles" => [id]}

    {:ok, bearer, _} =
      GSMLG.AdminWeb.Guardian.encode_and_sign(user, claims, token_type: "gao_knowledge_sync")

    bucket = ctx.source.bucket
    prefix = ".gsmlg-sync/v1/#{id}/#{Bundle.identity(user.id)}"
    {:ok, %{id: principal}} = IAM.User.create_user(name)

    {:ok, %{id: policy}} =
      IAM.Policy.create_policy(name, [
        %{
          effect: :allow,
          actions: ["s3:GetObject", "s3:GetObjectVersion"],
          resources: ["arn:aws:s3:::#{bucket}/docs/*"]
        },
        %{
          effect: :allow,
          actions: ["s3:PutObject"],
          resources: ["arn:aws:s3:::#{bucket}/#{prefix}/*"]
        }
      ])

    :ok = IAM.Policy.attach_policy(principal, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(principal)

    client = %{
      ctx.client
      | access_key_id: key.access_key_id,
        secret_access_key: key.secret_access_key
    }

    root = Path.join(ctx.root, name)
    File.mkdir_p!(root)

    %{
      base: "http://127.0.0.1:#{port}/api/gao_knowledge/sync/v1/#{id}",
      root: root,
      bearer: bearer,
      client: client,
      scope: nil,
      cursor: nil,
      entries: %{}
    }
  end

  def pull(replica) do
    action = if replica.cursor, do: :changes, else: :baseline
    pull_page(replica, action)
  end

  defp pull_page(replica, action) do
    params =
      if replica.cursor, do: %{"limit" => 1, "cursor" => replica.cursor}, else: %{"limit" => 1}

    {200, page} = post(replica, action, params)
    assert length(page["entries"]) <= 1
    assert is_nil(replica.scope) or replica.scope == page["scope"]
    replica = Enum.reduce(page["entries"], %{replica | scope: page["scope"]}, &install/2)
    replica = %{replica | cursor: page["cursor"]}
    if page["complete"], do: replica, else: pull_page(replica, action)
  end

  defp install(%{"kind" => "delete", "path" => path}, replica) do
    file = local(replica, path)
    if File.exists?(file), do: File.rm!(file)
    prune_empty(Path.dirname(file), replica.root)
    %{replica | entries: Map.delete(replica.entries, path)}
  end

  defp install(%{"kind" => "upsert", "path" => path} = entry, replica) do
    {200, loc} =
      post(replica, :download, %{
        "scope" => replica.scope,
        "path" => path,
        "revision" => entry["revision"]
      })

    {:ok, %{body: bytes}} =
      S3.get_object(replica.client, loc["bucket"], loc["key"], %{"VersionId" => loc["version_id"]})

    assert byte_size(bytes) == entry["size"]
    assert digest(bytes) == entry["sha256"]
    assert loc["sha256"] == entry["sha256"]
    file = local(replica, path)
    File.mkdir_p!(Path.dirname(file))
    tmp = Path.join(replica.root, ".incoming")
    File.write!(tmp, bytes)
    File.rename!(tmp, file)
    %{replica | entries: Map.put(replica.entries, path, entry)}
  end

  defp prune_empty(root, root), do: :ok

  defp prune_empty(directory, root) do
    case File.rmdir(directory) do
      :ok ->
        prune_empty(Path.dirname(directory), root)

      {:error, reason} when reason in [:enotempty, :eexist, :enoent] ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "remove directory", path: directory
    end
  end

  def prepare(replica, path, bytes) do
    request = %{"scope" => replica.scope, "request_id" => Ecto.UUID.generate()}

    request =
      if bytes do
        stage = Map.merge(request, %{"sha256" => digest(bytes), "size" => byte_size(bytes)})
        {200, loc} = post(replica, :stage, stage)
        {:ok, _} = S3.put_object(replica.client, loc["bucket"], loc["key"], bytes)
        stage
      else
        request
      end

    case replica.entries[path] do
      nil ->
        Map.merge(request, %{"path" => path, "action" => "create"})

      entry ->
        Map.merge(request, %{
          "path" => path,
          "action" => if(bytes, do: "replace", else: "delete"),
          "expected_revision" => entry["revision"]
        })
    end
  end

  def push(replica, request) do
    {200, %{"committed" => true} = receipt} = post(replica, :commit, request)
    # Replay the exact request, as if the connection had failed after publication.
    assert {200, ^receipt} = post(replica, :commit, request)
    assert {200, ^receipt} = post(replica, :receipt, Map.take(request, ~w(request_id scope)))
    receipt["operation_id"]
  end

  def contents(replica) do
    for file <- Path.wildcard(Path.join(replica.root, "**/*"), match_dot: true),
        File.regular?(file),
        into: %{} do
      {Path.relative_to(file, replica.root), File.read!(file)}
    end
  end

  defp local(replica, path) do
    {:ok, ^path} = Bundle.key(%{prefix: ""}, path)
    Path.join(replica.root, path)
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  def post(replica, action, params) do
    url = String.to_charlist("#{replica.base}/#{action}")

    headers = [
      {~c"accept", ~c"application/json"},
      {~c"authorization", String.to_charlist("Bearer " <> replica.bearer)}
    ]

    {:ok, {{_, code, _}, _, json}} =
      :httpc.request(
        :post,
        {url, headers, ~c"application/json", Jason.encode!(params)},
        [timeout: 10_000],
        body_format: :binary
      )

    {code, Jason.decode!(json)}
  end
end
