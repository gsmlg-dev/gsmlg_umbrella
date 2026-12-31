defmodule GSMLG.Storage.S3ResumeTest do
  use ExUnit.Case, async: true

  alias ExStorageServiceSdk.{Error, S3.Response}
  alias GSMLG.Storage.S3Client

  defmodule Transport do
    @behaviour ExStorageServiceSdk.Transport

    @impl true
    def request(_, request, opts) do
      headers = Map.new(request.headers, fn {name, value} -> {String.downcase(name), value} end)
      send(self(), {:get, headers["range"], headers["if-match"], opts[:max_attempts]})

      receive do
        {:response, response} -> {:ok, response}
      after
        0 -> raise "unexpected GET"
      end
    end

    @impl true
    def consume(response, acc, reducer, _opts) do
      with {:ok, next} <- write(response.body, acc, reducer) do
        case response.request_id do
          nil -> {:ok, next, %{}}
          reason -> {:error, Error.new(:transport, "stream interrupted", code: reason)}
        end
      end
    after
      close(response)
    end

    defp write("", acc, _reducer), do: {:ok, acc}
    defp write(chunk, acc, reducer), do: reducer.(chunk, acc)

    @impl true
    def close(_response) do
      send(self(), :response_closed)
      :ok
    end
  end

  @etag ~s("original-2")

  defp serve(body, length, opts \\ []) do
    range = opts[:range]
    etags = Keyword.get(opts, :etags, [@etag])
    headers = for etag <- etags, do: {"ETag", etag}
    headers = if range, do: [{"content-range", range} | headers], else: headers
    headers = if length, do: [{"content-length", to_string(length)} | headers], else: headers

    response = %Response{
      body: body,
      status: Keyword.get(opts, :status, if(range, do: 206, else: 200)),
      headers: headers,
      request_id: opts[:fault]
    }

    send(self(), {:response, response})
  end

  defp read(range \\ :full, opts \\ [resume: true], write \\ &write/2) do
    {:ok, client} =
      ExStorageServiceSdk.new(
        endpoint: "http://storage.test",
        unsigned: true,
        transport: Transport
      )

    owner = self()

    start = fn status, length, content_range ->
      send(owner, {:start, status, length, content_range})
      0
    end

    S3Client.stream_object(
      %{bucket: "attachments", client: client},
      "key",
      8,
      range,
      start,
      write,
      opts
    )
  end

  defp write(offset, chunk) do
    send(self(), {:write, offset, chunk})
    {:ok, offset + byte_size(chunk)}
  end

  test "continues a requested subrange twice without restarting the sink" do
    serve("cd", 5, range: "bytes 2-6/8", fault: :closed)
    serve("e", 3, range: "bytes 4-6/8", fault: :closed)
    serve("fg", 2, range: "bytes 5-6/8")
    assert {:ok, 5} = read({2, 6})
    assert_received {:get, "bytes=2-6", nil, _}
    assert_received {:start, 206, 5, "bytes 2-6/8"}
    assert_received {:write, 0, "cd"}
    assert_received :response_closed
    assert_received {:get, "bytes=4-6", @etag, 1}
    assert_received {:write, 2, "e"}
    assert_received :response_closed
    assert_received {:get, "bytes=5-6", @etag, 1}
    assert_received {:write, 3, "fg"}
    assert_received :response_closed
    refute_received {:start, _, _, _}
    refute_received {:write, _, _}
    refute_received :response_closed
  end

  test "stops after two resumes with the latest acknowledged state" do
    serve("abc", 8, fault: :closed)
    serve("d", 5, range: "bytes 3-7/8", fault: :closed)
    serve("ef", 4, range: "bytes 4-7/8", fault: :closed)
    assert {:interrupted, %Error{code: :closed}, 6} = read()
    assert_received {:start, 200, 8, nil}
    assert_received {:get, nil, nil, _}
    assert_received {:get, "bytes=3-7", @etag, 1}
    assert_received {:get, "bytes=4-7", @etag, 1}
    refute_received {:get, _, _, _}
    refute_received {:start, _, _, _}
  end

  test "a failed precondition cannot start a second response" do
    serve("a", 8, fault: :closed)
    serve("", 0, status: 412)
    assert {:interrupted, %Error{http_status: 412}, 1} = read()
    assert_received {:start, 200, 8, nil}
    assert_received {:write, 0, "a"}
    refute_received {:start, _, _, _}
    refute_received {:write, _, _}
  end

  test "closes invalid continuations before the sink sees their body" do
    for {length, opts} <- [
          {7, [range: "bytes 1-7/8", etags: [~s("changed")]]},
          {7, [range: "bytes 1-7/8", etags: []]},
          {7, [range: "bytes 0-6/8"]},
          {7, [range: "bytes 1-7/8", status: 200]},
          {6, [range: "bytes 1-7/8"]},
          {nil, [range: "bytes 1-7/8"]}
        ] do
      serve("a", 8, fault: :closed)
      serve("invalid", length, opts)
      assert {:interrupted, :invalid_s3_response, 1} = read()
      assert_received {:write, 0, "a"}
      refute_received {:write, _, _}
      assert_received :response_closed
      assert_received :response_closed
    end
  end

  test "a close before the first byte reopens only the original span with If-Match" do
    serve("", 8, fault: :closed)
    serve("abc", 8, range: "bytes 0-7/8", fault: :closed)
    serve("defgh", 5, range: "bytes 3-7/8")
    assert {:ok, 8} = read()
    assert_received {:get, nil, nil, _}
    assert_received {:start, 200, 8, nil}
    assert_received {:get, "bytes=0-7", @etag, 1}
    assert_received {:write, 0, "abc"}
    assert_received {:get, "bytes=3-7", @etag, 1}
    assert_received {:write, 3, "defgh"}
    refute_received {:start, _, _, _}
    refute_received {:write, _, _}
    refute_received {:get, _, _, _}
  end

  test "a continuation that delivers no bytes cannot trigger another GET" do
    serve("", 5, range: "bytes 2-6/8", fault: :closed)
    serve("", 5, range: "bytes 2-6/8", fault: :closed)
    assert {:interrupted, %Error{code: :closed}, 0} = read({2, 6})
    assert_received {:get, "bytes=2-6", nil, _}
    assert_received {:start, 206, 5, "bytes 2-6/8"}
    assert_received {:get, "bytes=2-6", @etag, 1}
    refute_received {:start, _, _, _}
    refute_received {:write, _, _}
    refute_received {:get, _, _, _}
  end

  test "requires a unique strong ETag, confirmed length and a nonempty remainder" do
    for tags <- [[], [@etag, @etag], [~s(W/"weak")], ["*"], [~s("one","two")]] do
      serve("a", 8, fault: :closed, etags: tags)
      assert {:interrupted, %Error{code: :closed}, 1} = read()
    end

    serve("a", nil, fault: :closed)
    assert {:interrupted, %Error{code: :closed}, 1} = read()
    serve("", 8, fault: :closed, etags: [])
    assert {:interrupted, %Error{code: :closed}, 0} = read()
    serve("abcdefgh", 8, fault: :closed)
    assert {:interrupted, %Error{code: :closed}, 8} = read()
    refute_received {:get, _, @etag, _}
  end

  test "stops immediately if the sink rejects a continuation" do
    serve("ab", 8, fault: :closed)
    serve("cd", 6, range: "bytes 2-7/8", fault: :closed)

    write = fn
      0, "ab" -> {:ok, 2}
      2, "cd" -> {:error, :closed}
    end

    assert {:interrupted, :closed, 2} = read(:full, [resume: true], write)
    assert_received :response_closed
    assert_received :response_closed
  end

  test "closes the response and deletes its private checkpoint on exceptions" do
    serve("ab", 8)

    assert_raise RuntimeError, "sink error", fn ->
      read(:full, [resume: true], fn _, _ ->
        [table] =
          for table <- :ets.all(),
              :ets.info(table, :owner) == self(),
              :ets.info(table, :name) == S3Client,
              do: table

        send(self(), {:table, table})
        raise "sink error"
      end)
    end

    assert_received :response_closed
    assert_received {:table, table}
    assert :ets.info(table) == :undefined
  end

  test "no implicit resumption, no retry on idle timeout or sink rejection" do
    serve("", 8, fault: :closed)
    assert {:interrupted, %Error{code: :closed}, 0} = read(:full, [])
    serve("ab", 8, fault: :closed)
    assert {:interrupted, %Error{code: :closed}, 0} = read(:full, [])
    serve("ab", 8, fault: :read_idle_timeout)
    assert {:interrupted, %Error{code: :read_idle_timeout}, 2} = read()
    serve("ab", 8)

    assert {:interrupted, :closed, 0} =
             read(:full, [resume: true], fn _, _ -> {:error, :closed} end)

    refute_received {:get, _, @etag, _}
  end
end
