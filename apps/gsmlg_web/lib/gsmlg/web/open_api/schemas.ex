defmodule GSMLG.Web.OpenApi.Schemas do
  @moduledoc false

  def components do
    %{
      "schemas" => schemas(),
      "securitySchemes" => %{
        "bearerAuth" => %{
          "type" => "http",
          "scheme" => "bearer",
          "bearerFormat" => "JWT",
          "description" => "Guardian access token"
        }
      }
    }
  end

  defp schemas do
    %{
      "ApiError" =>
        object(
          %{"errors" => free_object()},
          ["errors"]
        ),
      "AuthError" =>
        object(
          %{"message" => string()},
          ["message"]
        ),
      "Blog" =>
        object(
          %{
            "id" => %{"type" => "integer"},
            "title" => string(),
            "date" => string("date"),
            "author" => string(),
            "content" => string(),
            "slug" => string()
          },
          ["id", "title", "date", "author", "content", "slug"]
        ),
      "BlogList" =>
        object(
          %{"data" => array(ref("Blog"))},
          ["data"]
        ),
      "GeoData" =>
        object(%{
          "city" => nullable(string()),
          "country" => nullable(string()),
          "country_code" => nullable(string()),
          "continent" => nullable(string()),
          "continent_code" => nullable(string()),
          "latitude" => nullable(%{"type" => "number", "format" => "double"}),
          "longitude" => nullable(%{"type" => "number", "format" => "double"}),
          "timezone" => nullable(string()),
          "postal_code" => nullable(string()),
          "subdivision" => nullable(string())
        }),
      "GeoEnvelope" =>
        object(
          %{"data" => ref("GeoData")},
          ["data"]
        ),
      "WhoisEnvelope" =>
        object(
          %{
            "data" =>
              array(
                array(string())
                |> Map.merge(%{"minItems" => 2, "maxItems" => 2})
              )
          },
          ["data"]
        ),
      "RdapEnvelope" =>
        object(
          %{"data" => free_object()},
          ["data"]
        ),
      "MacVendorEnvelope" =>
        object(
          %{
            "data" =>
              object(
                %{"short" => string(), "full" => string()},
                ["short", "full"]
              )
          },
          ["data"]
        ),
      "SimpleError" =>
        object(
          %{"error" => string()},
          ["error"]
        ),
      "VapidKeyEnvelope" =>
        object(
          %{"public_key" => nullable(string())},
          ["public_key"]
        ),
      "WebPushSubscriptionInput" =>
        object(
          %{
            "subscription" =>
              object(
                %{
                  "endpoint" => string(),
                  "keys" => free_object(),
                  "expiration_time" => nullable(%{"type" => "integer"})
                },
                ["endpoint", "keys"]
              )
          },
          ["subscription"]
        ),
      "NotificationInput" =>
        object(
          %{"title" => string(), "body" => string()},
          ["title", "body"]
        ),
      "StatusEnvelope" =>
        object(
          %{"status" => string()},
          ["status"]
        ),
      "SubscriptionError" =>
        object(
          %{"errors" => string()},
          ["errors"]
        )
    }
  end

  defp ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}

  defp object(properties, required \\ [], opts \\ []) do
    %{
      "type" => "object",
      "properties" => properties
    }
    |> maybe_put("required", required, required != [])
    |> maybe_put(
      "additionalProperties",
      Keyword.get(opts, :additional_properties),
      Keyword.has_key?(opts, :additional_properties)
    )
  end

  defp free_object, do: %{"type" => "object", "additionalProperties" => true}
  defp array(items), do: %{"type" => "array", "items" => items}
  defp string, do: %{"type" => "string"}
  defp string(format), do: %{"type" => "string", "format" => format}
  defp nullable(schema), do: Map.put(schema, "nullable", true)

  defp maybe_put(map, key, value, true), do: Map.put(map, key, value)
  defp maybe_put(map, _key, _value, false), do: map
end
