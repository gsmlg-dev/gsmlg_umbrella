defmodule GSMLG.Commander.RequestDedupTest do
  use ExUnit.Case, async: true

  alias GSMLG.Commander.Protocol.{RPCRequest, RPCResponse}
  alias GSMLG.Commander.RequestDedup

  test "replays a completed request without executing it twice" do
    dedup = start_supervised!({RequestDedup, name: nil})
    request = request()
    response = response(request.request_id)

    assert :execute = RequestDedup.claim(dedup, request)
    assert :ok = RequestDedup.complete(dedup, request, response)
    assert {:replay, ^response} = RequestDedup.claim(dedup, request)

    retried = %{request | request_id: "00000000-0000-0000-0000-000000000003"}
    assert {:replay, ^response} = RequestDedup.claim(dedup, retried)
  end

  test "an unconfirmed browser close can be retried under the same key while preserving collisions" do
    dedup = start_supervised!({RequestDedup, name: nil})
    first = %{request() | operation: "session.close", payload: %{"session_id" => "one"}}
    unconfirmed = %{code: "session_close_unconfirmed", retryable: true}
    assert :execute = RequestDedup.claim(dedup, first)
    assert :ok = RequestDedup.complete(dedup, first, unconfirmed)
    retry = %{first | request_id: "00000000-0000-0000-0000-000000000002"}

    assert {:error, :idempotency_payload_collision} =
             RequestDedup.claim(dedup, %{retry | payload: %{"session_id" => "other"}})

    assert :new = RequestDedup.lookup(dedup, first)
    assert :execute = RequestDedup.claim(dedup, retry)
    assert {:in_progress, request_id} = RequestDedup.claim(dedup, first)
    assert request_id == retry.request_id

    assert {:error, :request_payload_collision} =
             RequestDedup.claim(dedup, %{first | idempotency_key: "changed"})

    assert {:error, :request_not_claimed} = RequestDedup.complete(dedup, first, unconfirmed)
    success = response(retry.request_id)
    assert :ok = RequestDedup.complete(dedup, retry, success)
    assert {:replay, ^success} = RequestDedup.claim(dedup, first)
    assert {:replay, ^success} = RequestDedup.claim(dedup, retry)
  end

  test "reclaiming a close with the same request ID works at capacity" do
    dedup = start_supervised!({RequestDedup, name: nil, max_entries: 1})
    close = %{request() | operation: "session.close", payload: %{"session_id" => "one"}}
    unconfirmed = %{code: "session_close_unconfirmed", retryable: true}
    assert :execute = RequestDedup.claim(dedup, close)
    assert :ok = RequestDedup.complete(dedup, close, unconfirmed)
    assert :execute = RequestDedup.claim(dedup, close)
    assert {:in_progress, _} = RequestDedup.claim(dedup, close)
    terminal = %{unconfirmed | retryable: false}
    assert :ok = RequestDedup.complete(dedup, close, terminal)
    assert {:replay, ^terminal} = RequestDedup.claim(dedup, close)
  end

  test "other operations keep their completed result even if the error is retryable" do
    dedup = start_supervised!({RequestDedup, name: nil})
    action = %{request() | operation: "session.act"}
    error = %{code: "session_close_unconfirmed", retryable: true}
    assert :execute = RequestDedup.claim(dedup, action)
    assert :ok = RequestDedup.complete(dedup, action, error)
    assert {:replay, ^error} = RequestDedup.claim(dedup, action)
  end

  test "rejects reuse of a request or idempotency key for a different payload" do
    dedup = start_supervised!({RequestDedup, name: nil})
    request = request()

    assert :execute = RequestDedup.claim(dedup, request)

    assert {:error, :request_payload_collision} =
             RequestDedup.claim(dedup, %{request | payload: %{"secret" => "changed"}})

    retried = %{
      request
      | request_id: "00000000-0000-0000-0000-000000000003",
        payload: %{"secret" => "changed"}
    }

    assert {:error, :idempotency_payload_collision} = RequestDedup.claim(dedup, retried)
  end

  test "reports an in-progress duplicate instead of running it again" do
    dedup = start_supervised!({RequestDedup, name: nil})
    request = request()
    request_id = request.request_id

    assert :execute = RequestDedup.claim(dedup, request)
    assert {:in_progress, ^request_id} = RequestDedup.claim(dedup, request)
  end

  test "request id collision includes a changed idempotency key" do
    dedup = start_supervised!({RequestDedup, name: nil})
    request = request()

    assert :execute = RequestDedup.claim(dedup, request)

    assert {:error, :request_payload_collision} =
             RequestDedup.claim(dedup, %{request | idempotency_key: "different-key"})
  end

  test "expires old entries and bounds completed request storage" do
    dedup = start_supervised!({RequestDedup, name: nil, ttl_ms: 15, max_entries: 2})
    first = request()
    second = request("00000000-0000-0000-0000-000000000002", "second")
    third = request("00000000-0000-0000-0000-000000000003", "third")

    for item <- [first, second, third] do
      assert :execute = RequestDedup.claim(dedup, item)
      assert :ok = RequestDedup.complete(dedup, item, response(item.request_id))
    end

    assert :execute = RequestDedup.claim(dedup, first)
    Process.sleep(20)
    assert :execute = RequestDedup.claim(dedup, second)
  end

  defp request(
         request_id \\ "00000000-0000-0000-0000-000000000001",
         idempotency_key \\ "manager-status-1"
       ) do
    %RPCRequest{
      protocol_version: 1,
      request_id: request_id,
      capability: "browser.control",
      capability_version: 1,
      operation: "manager.status",
      idempotency_key: idempotency_key,
      deadline_at: DateTime.utc_now() |> DateTime.add(60, :second) |> DateTime.to_iso8601(),
      payload: %{"secret" => "not-for-telemetry"}
    }
  end

  defp response(request_id) do
    %RPCResponse{protocol_version: 1, request_id: request_id, result: %{"status" => "ok"}}
  end
end
