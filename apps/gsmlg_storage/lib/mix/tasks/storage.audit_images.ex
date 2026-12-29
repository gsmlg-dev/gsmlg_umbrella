defmodule Mix.Tasks.Storage.AuditImages do
  use Mix.Task

  alias GSMLG.Storage.{ImageAudit, S3Client}

  @shortdoc "Audit active image originals on one explicit, read-only S3 connection"
  @moduledoc """
  Run with `mix storage.audit_images --endpoint URL --bucket NAME` and read-only
  AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY. See docs/storage/image-audit.md.
  """

  @requirements ["compile"]
  @switches [
    endpoint: :string,
    bucket: :string,
    region: :string,
    page_size: :integer,
    pause_ms: :integer,
    max_pages: :integer,
    resume: :string,
    verify_all: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    # Starting the umbrella would also start the storage cleanup worker.
    with {opts, [], []} <- OptionParser.parse(args, strict: @switches),
         true <- opts[:bucket] not in [nil, ""] and opts[:endpoint] not in [nil, ""],
         {:ok, _} <- Application.ensure_all_started(:ex_storage_service_sdk),
         {:ok, backend} <-
           S3Client.capture_backend(
             s3_endpoint: opts[:endpoint],
             s3_bucket: opts[:bucket],
             s3_region: Keyword.get(opts, :region, "us-east-1")
           ) do
      scan(backend, Keyword.drop(opts, [:endpoint, :bucket, :region]))
    else
      _ -> Mix.raise("Check audit options, S3 endpoint, bucket and read-only AWS credentials")
    end
  end

  defp scan(backend, opts) do
    emit = fn event -> IO.puts(JSON.encode!(event)) end

    case ImageAudit.scan(backend, emit, opts) do
      {:ok, _} -> :ok
      {:error, reason} -> Mix.raise("Image audit stopped (#{reason})")
    end
  end
end
