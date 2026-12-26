defmodule GSMLG.Web.OpenApiSpecTest do
  use ExUnit.Case, async: true

  alias OpenApiSpex.OpenApi

  setup do
    spec = GSMLG.Web.ApiSpec.spec()
    document = OpenApi.to_map(spec)

    %{
      spec: spec,
      document: document,
      schemas: document["components"]["schemas"],
      components: document["components"]
    }
  end

  test "builds a serializable OpenAPI document with resolvable schema references", %{
    spec: spec,
    document: document,
    schemas: schemas
  } do
    assert %OpenApi{} = spec

    assert document ==
             document
             |> OpenApi.from_map()
             |> OpenApi.to_map()

    assert {:ok, _json} = Jason.encode(document)

    referenced_schema_names =
      document
      |> collect_refs()
      |> Enum.filter(&String.starts_with?(&1, "#/components/schemas/"))
      |> Enum.map(&String.replace_prefix(&1, "#/components/schemas/", ""))
      |> MapSet.new()

    assert MapSet.subset?(referenced_schema_names, MapSet.new(Map.keys(schemas)))
  end

  test "documents the web push subscription wrapper", %{schemas: schemas} do
    assert required_fields(schemas["WebPushSubscriptionInput"]) == MapSet.new(~w(subscription))
  end

  test "documents the standard API error envelope", %{schemas: schemas} do
    assert required_fields(schemas["ApiError"]) == MapSet.new(~w(errors))
  end

  test "keeps the Guardian bearer security scheme", %{components: components} do
    assert components["securitySchemes"]["bearerAuth"] == %{
             "type" => "http",
             "scheme" => "bearer",
             "bearerFormat" => "JWT",
             "description" => "Guardian access token"
           }
  end

  test "documents the public blog API operation", %{document: document} do
    assert %{"get" => %{"operationId" => "listBlogs"}} = document["paths"]["/api/blogs"]
  end

  test "excludes retired note product paths and schemas", %{document: document, schemas: schemas} do
    refute Enum.any?(Map.keys(document["paths"]), fn path ->
             String.starts_with?(path, ["/api/notes", "/api/gao_notes", "/notes/", "/mcp"]) or
               path in [
                 "/api/trash",
                 "/api/labels",
                 "/api/dashboard",
                 "/api/render",
                 "/api/export/capabilities"
               ]
           end)

    retired_schemas =
      ~w(Label LabelSetting Attachment Note NoteEnvelope NoteList LabelSettingList AttachmentInput NoteCreateInput NoteUpdateInput)

    assert MapSet.disjoint?(MapSet.new(Map.keys(schemas)), MapSet.new(retired_schemas))
  end

  test "documents toolbox and web push operations with runtime fidelity", %{
    document: document
  } do
    paths = document["paths"]

    assert %{"get" => %{"operationId" => "ipGeo"} = ip_geo} = paths["/api/toolbox/ip_geo"]
    assert %{"get" => %{"operationId" => "whois"} = whois} = paths["/api/toolbox/whois"]
    assert %{"get" => %{"operationId" => "rdap"} = rdap} = paths["/api/toolbox/whois/rdap"]

    assert %{"get" => %{"operationId" => "macManufacturer"} = mac} =
             paths["/api/toolbox/mac_manufacturer"]

    assert %{"get" => %{"operationId" => "ipToGeomap"} = ip_to_geomap} =
             paths["/api/toolbox/ip_to_geomap"]

    assert %{"get" => %{"operationId" => "getVapidPublicKey"} = vapid} =
             paths["/api/vapid-public-key"]

    assert %{"post" => %{"operationId" => "subscribeWebPush"} = subscribe} =
             paths["/api/subscribe"]

    assert %{"post" => %{"operationId" => "sendWebPushNotification"} = send_notification} =
             paths["/api/send-notification"]

    for operation <- [ip_geo, whois, rdap, mac, ip_to_geomap, vapid, subscribe] do
      assert operation["security"] == [%{}, %{"bearerAuth" => []}]
    end

    assert send_notification["security"] == [%{"bearerAuth" => []}]

    assert %{"required" => true, "schema" => %{"type" => "string"}} =
             parameter(ip_geo, "ip")

    assert %{"required" => true, "schema" => %{"type" => "string"}} =
             parameter(whois, "look_for")

    assert %{
             "schema" => %{
               "type" => "string",
               "enum" => ["domain", "ip", "asn"],
               "default" => "domain"
             }
           } = parameter(rdap, "type")

    assert %{"required" => true, "schema" => %{"type" => "string"}} = parameter(mac, "mac")

    assert %{"required" => true, "schema" => %{"type" => "string"}} =
             parameter(ip_to_geomap, "ip")

    assert_json_response(ip_geo, "200", "GeoEnvelope")
    assert_json_response(ip_geo, "422", "SimpleError")
    assert_json_response(ip_to_geomap, "200", "GeoEnvelope")
    refute Map.has_key?(ip_to_geomap["responses"], "422")
    assert_json_response(vapid, "200", "VapidKeyEnvelope")

    assert_request_body(subscribe, "WebPushSubscriptionInput")
    assert_json_response(subscribe, "200", "StatusEnvelope")
    assert_json_response(subscribe, "422", "SubscriptionError")
    assert_request_body(send_notification, "NotificationInput")
    assert_auth_error_response(send_notification)
    assert subscribe["description"] =~ "does not enforce"
    assert send_notification["description"] =~ "dispatch attempted"
  end

  test "matches the public API router operation surface", %{document: document} do
    router_operation_pairs =
      GSMLG.Web.Router.__routes__()
      |> Enum.filter(fn route ->
        route.path == "/api" or String.starts_with?(route.path, "/api/")
      end)
      |> Enum.reject(&(&1.path == "/api/*request_path"))
      |> Enum.filter(&(&1.verb in [:get, :post, :put, :patch, :delete]))
      |> Enum.map(&{&1.verb, normalize_api_path(&1.path)})
      |> MapSet.new()

    assert router_operation_pairs == operation_pairs(document)
    assert MapSet.size(router_operation_pairs) == 10
    assert MapSet.member?(router_operation_pairs, {:get, "/api/openapi.json"})

    refute Enum.any?(router_operation_pairs, fn {_verb, path} ->
             String.contains?(path, "/mcp")
           end)

    refute MapSet.member?(router_operation_pairs, {:get, "/api/blogs/{id}"})
  end

  defp required_fields(schema), do: MapSet.new(schema["required"])

  defp operation_pairs(document) do
    document["paths"]
    |> Enum.flat_map(fn {path, operations} ->
      for {verb, _operation} <- operations,
          verb in ~w(get post put patch delete),
          do: {String.to_existing_atom(verb), path}
    end)
    |> MapSet.new()
  end

  defp normalize_api_path(path) do
    Regex.replace(~r/[:*]([a-zA-Z_][a-zA-Z0-9_]*)/, path, "{\\1}")
  end

  defp parameter(operation, name) do
    Enum.find(operation["parameters"], &(&1["name"] == name))
  end

  defp assert_request_body(operation, schema_name) do
    assert %{
             "requestBody" => %{
               "content" => %{
                 "application/json" => %{
                   "schema" => %{"$ref" => "#/components/schemas/" <> ^schema_name}
                 }
               }
             }
           } = operation
  end

  defp assert_auth_error_response(operation) do
    assert %{
             "content" => %{
               "application/json" => %{
                 "schema" => %{"$ref" => "#/components/schemas/AuthError"}
               }
             }
           } = operation["responses"]["401"]
  end

  defp assert_json_response(operation, status, schema_name) do
    assert %{
             "content" => %{
               "application/json" => %{
                 "schema" => %{"$ref" => "#/components/schemas/" <> ^schema_name}
               }
             }
           } = operation["responses"][status]
  end

  defp collect_refs(value) when is_map(value) do
    Enum.flat_map(value, fn
      {"$ref", ref} when is_binary(ref) -> [ref]
      {_key, nested} -> collect_refs(nested)
    end)
  end

  defp collect_refs(value) when is_list(value), do: Enum.flat_map(value, &collect_refs/1)
  defp collect_refs(_value), do: []
end
