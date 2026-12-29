defmodule GSMLG.AdminWeb.BrowserLiveTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  defmodule ArtifactS3Stub do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{owner: owner, object: object}) do
      ranges = get_req_header(conn, "range")
      send(owner, {:artifact_s3_get, conn.request_path, ranges})
      size = byte_size(object)

      case ranges do
        [] ->
          send_resp(conn, 200, object)

        ["bytes=2-4"] ->
          conn
          |> put_resp_header("content-range", "bytes 2-4/#{size}")
          |> send_resp(206, binary_part(object, 2, 3))

        ["bytes=5-7"] ->
          conn |> put_resp_header("content-range", "bytes 0-2/#{size}") |> send_resp(206, "abc")

        ["bytes=8-10"] ->
          send_resp(conn, 200, object)

        ["bytes=17-19"] ->
          send_resp(conn, 206, "abc")

        ["bytes=" <> range] when range in ["11-13", "14-16"] ->
          conn =
            conn
            |> put_resp_header("content-range", "bytes #{range}/#{size}")
            |> send_chunked(206)

          {:ok, conn} = chunk(conn, if(range == "11-13", do: "ab", else: "abcd"))
          conn
      end
    end
  end

  defmodule SwitchingCatalog do
    def get_object(backend, key) do
      Application.put_env(:gsmlg_storage, :s3_bucket, "changed")
      GSMLG.Storage.TestCatalogClient.get_object(backend, key)
    end
  end

  import GSMLG.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GSMLG.Browser.{Artifact, Job, JobEvent, Node, Profile, Session}
  alias GSMLG.CommandPlatform.AgentRegistry
  alias GSMLG.Repo
  alias GSMLG.Storage.{StorageFile, TestCatalogClient}

  @secret_key_base String.duplicate("r", 64)

  setup %{conn: conn} do
    TestCatalogClient.setup!()
    endpoint_config = Application.get_env(:gsmlg_admin_web, GSMLG.AdminWeb.Endpoint, [])
    browser_config = Application.get_all_env(:gsmlg_browser)

    Application.put_env(
      :gsmlg_admin_web,
      GSMLG.AdminWeb.Endpoint,
      Keyword.put(endpoint_config, :secret_key_base, @secret_key_base)
    )

    Application.put_env(:gsmlg_browser, :enabled, true)

    user = user_fixture()

    {:ok, token, _claims} =
      GSMLG.AdminWeb.Guardian.encode_and_sign(user, %{}, token_type: "access")

    conn =
      conn
      |> Map.put(:secret_key_base, @secret_key_base)
      |> Plug.Test.init_test_session(%{})
      |> Guardian.Plug.sign_in(GSMLG.AdminWeb.Guardian, user, %{}, token_type: "access")
      |> Plug.Conn.put_session(:guardian_default_token, token)

    on_exit(fn ->
      Application.put_env(:gsmlg_admin_web, GSMLG.AdminWeb.Endpoint, endpoint_config)

      for {key, _value} <- Application.get_all_env(:gsmlg_browser) do
        Application.delete_env(:gsmlg_browser, key)
      end

      for {key, value} <- browser_config do
        Application.put_env(:gsmlg_browser, key, value)
      end
    end)

    %{conn: conn, user: user}
  end

  test "all required Browser pages render stable accessible states", %{conn: conn} do
    for {path, selector} <- [
          {"/browser", "#browser-dashboard"},
          {"/browser/nodes", "#browser-nodes"},
          {"/browser/profiles", "#browser-profiles"},
          {"/browser/sessions", "#browser-sessions"},
          {"/browser/jobs", "#browser-jobs"},
          {"/browser/jobs/new", "#browser-job-new"},
          {"/browser/settings", "#browser-settings"}
        ] do
      assert {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "main#browser-control")

      assert has_element?(
               view,
               "#browser-control h1 svg[data-icon='brand:gsmlg-umbrella-browser']"
             )

      assert has_element?(view, selector)
      assert has_element?(view, "#browser-navigation[aria-label='Browser Control']")
    end
  end

  test "active Browser navigation uses a theme-safe high-contrast color pair", %{conn: conn} do
    assert {:ok, view, _html} = live(conn, "/browser/settings")

    assert has_element?(
             view,
             "#browser-navigation a[aria-current='page'].bg-primary-container.text-on-primary-container",
             "Settings"
           )
  end

  test "refresh exposes an explicit loading state before replacing the page data", %{conn: conn} do
    assert {:ok, view, _html} = live(conn, "/browser")

    html = view |> element("#browser-refresh") |> render_click()

    assert html =~ ~s(id="browser-loading")
    assert html =~ ~s(role="status")
    refute render(view) =~ ~s(id="browser-loading")
  end

  test "new-job form builds the complete versioned workflow contracts", %{
    conn: conn,
    user: user
  } do
    %{node: node, profile: profile} = insert_inventory()
    %{node: youtube_node, profile: youtube_profile} = insert_inventory()
    register_browser_agent(node)
    register_browser_agent(youtube_node)

    deep_key = "ui-deep-#{System.unique_integer([:positive])}"
    assert {:ok, deep_view, _html} = live(conn, "/browser/jobs/new")
    put_live_testing_mode(deep_view, :manual)

    assert has_element?(deep_view, "#browser-required-output-report-markdown", "Markdown report")
    assert has_element?(deep_view, "#browser-required-output-report-json", "Structured JSON")
    assert has_element?(deep_view, "#browser-required-output-sources-json", "Sources JSON")
    assert has_element?(deep_view, "#browser-job-report-html")
    assert has_element?(deep_view, "#browser-job-screenshot-png")

    _deep_submit =
      deep_view
      |> form("#browser-job-form",
        job: %{
          workflow: "gemini.deep_research",
          workflow_version: "1",
          prompt: "Research a bounded topic",
          output_locale: "en",
          research_scope: "public web sources",
          required_sections: "Summary\nEvidence",
          node_id: node.id,
          profile_id: profile.id,
          idempotency_key: deep_key,
          report_html: "true",
          screenshot_png: "true",
          auto_approve_plan: "true"
        }
      )
      |> render_submit()

    deep_job = Repo.get_by!(Job, requested_by_actor_id: user.id, idempotency_key: deep_key)
    assert_redirect(deep_view, "/browser/jobs/#{deep_job.id}")

    assert deep_job.input == %{
             "auto_approve_plan" => true,
             "output_locale" => "en",
             "prompt" => "Research a bounded topic",
             "required_sections" => ["Summary", "Evidence"],
             "research_scope" => "public web sources"
           }

    assert deep_job.output_formats == [
             "report.markdown",
             "report.json",
             "sources.json",
             "report.html",
             "screenshot.png"
           ]

    youtube_key = "ui-youtube-#{System.unique_integer([:positive])}"
    assert {:ok, youtube_view, _html} = live(conn, "/browser/jobs/new")
    put_live_testing_mode(youtube_view, :manual)

    _youtube_submit =
      youtube_view
      |> form("#browser-job-form",
        job: %{
          workflow: "gemini.youtube_analysis",
          workflow_version: "1",
          youtube_url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
          analysis_profile: "technical_review",
          output_locale: "en",
          custom_instructions: "Include timestamps.",
          use_deep_research: "true",
          node_id: youtube_node.id,
          profile_id: youtube_profile.id,
          idempotency_key: youtube_key,
          report_html: "true"
        }
      )
      |> render_submit()

    youtube_job = Repo.get_by!(Job, requested_by_actor_id: user.id, idempotency_key: youtube_key)
    assert_redirect(youtube_view, "/browser/jobs/#{youtube_job.id}")

    assert youtube_job.input == %{
             "analysis_profile" => "technical_review",
             "custom_instructions" => "Include timestamps.",
             "output_locale" => "en",
             "use_deep_research" => true,
             "youtube_url" => "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
           }

    assert youtube_job.output_formats == [
             "report.markdown",
             "report.json",
             "sources.json",
             "report.html"
           ]
  end

  test "forged LiveView events reject malformed workflow versions and missing job context", %{
    conn: conn,
    user: user
  } do
    %{node: node, profile: profile} = insert_inventory()
    register_browser_agent(node)

    assert {:ok, new_view, _html} = live(conn, "/browser/jobs/new")

    html =
      render_hook(new_view, "create_job", %{
        "job" => %{
          "workflow" => "gemini.deep_research",
          "workflow_version" => "not-a-version",
          "prompt" => "Research a bounded topic",
          "output_locale" => "en",
          "research_scope" => "public web sources",
          "required_sections" => "Summary",
          "node_id" => node.id,
          "profile_id" => profile.id,
          "idempotency_key" => "malformed-version-#{System.unique_integer([:positive])}",
          "auto_approve_plan" => "true"
        }
      })

    assert html =~ "The browser request is invalid."
    refute Repo.get_by(Job, requested_by_actor_id: user.id)

    assert {:ok, dashboard, _html} = live(conn, "/browser")

    assert render_hook(dashboard, "job_action", %{"action" => "cancel"}) =~
             "Unsupported job action"
  end

  test "dashboard and inventory render sanitized fleet state", %{conn: conn, user: user} do
    %{node: node, profile: profile} = insert_inventory()

    register_browser_agent(node)

    session =
      %Session{}
      |> Session.changeset(%{
        node_id: node.id,
        profile_id: profile.id,
        mode: "automation",
        status: "ready",
        owner_actor_id: user.id,
        expires_at: DateTime.add(DateTime.utc_now(), 600, :second)
      })
      |> Repo.insert!()

    {:ok, dashboard, _html} = live(conn, "/browser")
    assert has_element?(dashboard, "#browser-online-nodes", "1")
    assert has_element?(dashboard, "#browser-available-profiles", "1")
    assert has_element?(dashboard, "#browser-active-sessions", "1")
    assert has_element?(dashboard, "#browser-node-states", "online 1")
    assert has_element?(dashboard, "#browser-profile-states", "available 1")
    assert has_element?(dashboard, "#browser-manager-states", "available 1")
    assert has_element?(dashboard, "#browser-tls-states", "verified 1")
    assert has_element?(dashboard, "#browser-artifact-states", "none")

    {:ok, sessions, _html} = live(conn, "/browser/sessions")
    assert has_element?(sessions, "#browser-session-#{session.id}", "ready")

    {:ok, nodes, _html} = live(conn, "/commander/#{node.commander_id}/browser")
    assert has_element?(nodes, "#browser-node-#{node.id}", node.commander_id)

    assert has_element?(
             nodes,
             "#browser-node-#{node.id} dt svg[data-icon='brand:gsmlg-umbrella-browser-agent']"
           )

    assert has_element?(nodes, "#browser-node-#{node.id}", "1.2.3")
    assert has_element?(nodes, "#browser-node-#{node.id}", "130.0.1")
    refute render(nodes) =~ "secret"
  end

  test "an already-open node inventory discovers Commander Browser Agent connections", %{
    conn: conn
  } do
    commander_id = "connected-browser-#{System.unique_integer([:positive])}"
    connection_id = {:browser_live_test, commander_id}

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(30, :day)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    assert {:ok, view, _html} = live(conn, "/browser/nodes")
    refute render(view) =~ commander_id

    info = %{
      protocol_version: 1,
      tls: %{
        "status" => "verified",
        "certificate_expires_at" => expires_at
      },
      capability_descriptors: [
        %{
          "id" => "browser.control",
          "version" => 1,
          "backend" => "cloakbrowser",
          "operations" => ["profiles.list"],
          "limits" => %{
            "max_profiles_running" => 1,
            "max_sessions" => 2,
            "max_workflows" => 1
          },
          "workflows" => ["gemini.deep_research/v1"]
        }
      ]
    }

    {:ok, generation} =
      AgentRegistry.activate_agent(commander_id, self(), info, connection_id)

    on_exit(fn -> AgentRegistry.unregister_agent(commander_id, self(), generation) end)

    assert has_element?(view, "#browser-nodes", commander_id)
    assert has_element?(view, "#browser-nodes", "browser.control/v1")
    assert has_element?(view, "#browser-nodes", "cloakbrowser")

    assert %Node{id: node_id, commander_id: ^commander_id} =
             Repo.get_by(Node, commander_id: commander_id)

    assert has_element?(view, "#browser-node-#{node_id}-tls", "verified")
    assert has_element?(view, "#browser-node-#{node_id}-tls", expires_at)
    assert has_element?(view, "#browser-node-#{node_id}-tls", "remaining")
    assert render(view) =~ "max_sessions"

    :ok = AgentRegistry.unregister_agent(commander_id, self(), generation)
    assert has_element?(view, "#browser-nodes", "offline")
  end

  test "profile inventory configures enabled, default, and canonical origin policy", %{conn: conn} do
    %{node: node, profile: original_default} = insert_inventory()

    configured =
      %Profile{}
      |> Profile.changeset(%{
        node_id: node.id,
        external_id: "profile-configured-#{System.unique_integer([:positive])}",
        name: "Configurable profile",
        backend: node.default_backend,
        is_default: false,
        runtime_status: "running",
        automation_status: "available"
      })
      |> Repo.insert!()

    assert {:ok, view, _html} = live(conn, "/browser/profiles")

    view
    |> form("#browser-profile-policy-#{configured.id}",
      profile: %{
        id: configured.id,
        enabled: "true",
        is_default: "true",
        allowed_origins: "https://gemini.google.com\nhttps://www.youtube.com"
      }
    )
    |> render_submit()

    assert %Profile{
             enabled: true,
             is_default: true,
             policy: %{
               "allowed_origins" => [
                 "https://gemini.google.com",
                 "https://www.youtube.com"
               ]
             }
           } = Repo.get!(Profile, configured.id)

    refute Repo.get!(Profile, original_default.id).is_default
    assert has_element?(view, "#browser-profile-#{configured.id}", "default")
    assert has_element?(view, "#browser-profile-policy-#{configured.id}", "Save policy")
  end

  test "job detail displays phase, intervention, events, and verified artifacts", %{
    conn: conn,
    user: user
  } do
    %{node: node, profile: profile} = insert_inventory()
    remote_execution_id = Ecto.UUID.generate()

    session =
      %Session{}
      |> Session.changeset(%{
        node_id: node.id,
        profile_id: profile.id,
        remote_session_id: Ecto.UUID.generate(),
        mode: "automation",
        status: "waiting_human",
        owner_actor_id: user.id,
        expires_at: DateTime.add(DateTime.utc_now(), 600, :second)
      })
      |> Repo.insert!()

    job =
      %Job{}
      |> Job.create_changeset(%{
        node_id: node.id,
        profile_id: profile.id,
        session_id: session.id,
        remote_execution_id: remote_execution_id,
        workflow: "gemini.deep_research",
        workflow_version: 1,
        status: "waiting_human",
        phase: "login_required",
        chat_url: "https://gemini.google.com/app/authorized-chat",
        input: %{"prompt" => "sensitive prompt"},
        output_formats: ["report.markdown", "report.json", "sources.json"],
        idempotency_key: Ecto.UUID.generate(),
        requested_by_actor_id: user.id,
        deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
      })
      |> Repo.insert!()

    event =
      %JobEvent{}
      |> JobEvent.changeset(%{
        job_id: job.id,
        remote_execution_id: remote_execution_id,
        sequence: 1,
        event: "intervention.required",
        phase: "login_required",
        metadata: %{"reason" => "login_required"},
        occurred_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    content = "# Verified report\n"
    artifact_id = Ecto.UUID.generate()

    %Artifact{}
    |> Artifact.manifest_changeset(%{
      id: artifact_id,
      job_id: job.id,
      kind: "report.markdown",
      mime: "text/markdown",
      filename: "report.md",
      size: byte_size(content),
      sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower),
      transfer_mode: "inline",
      status: "verified",
      storage_type: "inline",
      inline_content: content,
      verified_at: DateTime.utc_now(),
      ack_status: "acked"
    })
    |> Repo.insert!()

    {:ok, view, html} = live(conn, "/browser/jobs/#{job.id}")

    assert has_element?(view, "#browser-job-detail-#{job.id}", "login_required")
    assert has_element?(view, "#browser-job-intervention")
    assert has_element?(view, "#browser-job-intervention-reason", "login_required")
    assert has_element?(view, "#browser-job-intervention-profile", profile.id)
    assert has_element?(view, "#browser-job-manual-lease-state", "Automation paused")
    assert has_element?(view, "#browser-job-intervention-instructions", "Sign in")
    assert has_element?(view, "#browser-job-ssh-tunnel", "ssh -N -L")
    assert has_element?(view, "#browser-job-event-#{event.sequence}", "intervention.required")
    assert has_element?(view, "#browser-artifact-#{artifact_id}", "report.md")
    assert has_element?(view, "#browser-job-cancel")
    assert has_element?(view, "#browser-job-retry[disabled]")
    assert has_element?(view, "#browser-job-resume")
    assert has_element?(view, "#browser-job-reconcile")
    assert has_element?(view, "#browser-job-result-summary")
    assert has_element?(view, "#browser-job-result-status", "waiting_human")
    assert has_element?(view, "#browser-job-manual-acquire", "Acquire manual lease")
    assert has_element?(view, "#browser-job-manual-release", "Release manual lease")

    assert has_element?(
             view,
             "#browser-job-chat-url[href='https://gemini.google.com/app/authorized-chat']"
           )

    refute html =~ "sensitive prompt"

    download = get(conn, "/browser/artifacts/#{artifact_id}/content")
    assert response(download, 200) == content
    assert get_resp_header(download, "cache-control") == ["private, no-store"]
    assert get_resp_header(download, "x-content-type-options") == ["nosniff"]

    assert get_resp_header(download, "x-artifact-sha256") == [
             :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
           ]

    partial =
      conn
      |> put_req_header("range", "bytes=0-3")
      |> get("/browser/artifacts/#{artifact_id}/content")

    assert response(partial, 206) == "# Ve"
    assert get_resp_header(partial, "content-range") == ["bytes 0-3/#{byte_size(content)}"]

    %JobEvent{}
    |> JobEvent.changeset(%{
      job_id: job.id,
      remote_execution_id: remote_execution_id,
      sequence: 2,
      event: "intervention.cleared",
      phase: "resuming",
      metadata: %{},
      occurred_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    job
    |> Job.transition_changeset(%{status: "running", phase: "resuming"})
    |> Repo.update!()

    view |> element("#browser-refresh") |> render_click()
    refute has_element?(view, "#browser-job-intervention")
  end

  test "queued jobs can be cancelled", %{conn: conn, user: user} do
    %{node: node, profile: profile} = insert_inventory()

    job =
      %Job{}
      |> Job.create_changeset(%{
        node_id: node.id,
        profile_id: profile.id,
        workflow: "gemini.deep_research",
        workflow_version: 1,
        status: "queued",
        input: %{},
        output_formats: ["report.markdown", "report.json", "sources.json"],
        idempotency_key: Ecto.UUID.generate(),
        requested_by_actor_id: user.id,
        deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
      })
      |> Repo.insert!()

    assert {:ok, view, _html} = live(conn, "/browser/jobs/#{job.id}")
    assert has_element?(view, "#browser-job-cancel")
    refute has_element?(view, "#browser-job-cancel[disabled]")
  end

  test "both download routes validate ranges before success and use one upstream GET", %{
    conn: conn,
    user: user
  } do
    object = :binary.copy("abcdefghij", 13_200)
    artifact = stored_artifact(user, object)

    for {conn, path} <- download_routes(conn, user, artifact) do
      assert response(get(conn, path), 200) == object
      assert_received {:artifact_s3_get, _, []}
      refute_received {:artifact_s3_get, _, _}

      partial = conn |> put_req_header("range", "bytes=2-4") |> get(path)
      assert response(partial, 206) == "cde"
      assert get_resp_header(partial, "content-range") == ["bytes 2-4/#{byte_size(object)}"]
      assert_received {:artifact_s3_get, _, ["bytes=2-4"]}

      for range <- ["bytes=5-7", "bytes=8-10", "bytes=17-19"] do
        failed = conn |> put_req_header("range", range) |> get(path)
        assert failed.status == 503
        refute failed.resp_body =~ "abc"
        assert_received {:artifact_s3_get, _, [^range]}
      end

      invalid = conn |> put_req_header("range", "bytes=-0") |> get(path)
      assert invalid.status == 416
      assert get_resp_header(invalid, "content-range") == ["bytes */#{byte_size(object)}"]
      refute_received {:artifact_s3_get, _, _}
    end

    assert {:ok, "cde"} = GSMLG.Browser.read_artifact_range(user, artifact.id, 2, 4)

    assert {:error, %{code: "storage_failed"}} =
             GSMLG.Browser.read_artifact_range(user, artifact.id, 5, 7)
  end

  test "inline downloads slice across the chunk boundary without fetching storage", %{
    conn: conn,
    user: user
  } do
    bytes = :binary.copy("abcdefgh", 9_000)

    artifact =
      user
      |> stored_artifact(bytes)
      |> Ecto.Changeset.change(
        storage_type: "inline",
        transfer_mode: "inline",
        inline_content: bytes,
        storage_ref: nil
      )
      |> Repo.update!()

    for {conn, path} <- download_routes(conn, user, artifact) do
      assert response(get(conn, path), 200) == bytes
      part = conn |> put_req_header("range", "bytes=65534-65537") |> get(path)
      assert response(part, 206) == "ghab"
      assert get_resp_header(part, "content-range") == ["bytes 65534-65537/72000"]
    end

    refute_received {:artifact_s3_get, _, _}
  end

  test "short and oversized upstream bodies interrupt the response without retry", %{
    conn: conn,
    user: user
  } do
    artifact = stored_artifact(user, String.duplicate("abc", 10))

    for {conn, path} <- download_routes(conn, user, artifact),
        range <- ["bytes=11-13", "bytes=14-16"] do
      assert {:shutdown, :browser_artifact_read_failed} =
               catch_exit(conn |> put_req_header("range", range) |> get(path))

      assert_received {:artifact_s3_get, _, [^range]}
      refute_received {:artifact_s3_get, _, _}
    end
  end

  test "authorized downloads pin the backend and refuse changed manifests", %{
    conn: conn,
    user: user
  } do
    artifact = stored_artifact(user, "abcdef")
    routes = download_routes(conn, user, artifact)
    Application.put_env(:gsmlg_storage, :catalog_s3_client, SwitchingCatalog)

    for {conn, path} <- routes do
      Application.put_env(:gsmlg_storage, :s3_bucket, "gsmlg-storage")
      assert response(get(conn, path), 200) == "abcdef"
      assert_received {:artifact_s3_get, "/gsmlg-storage/browser/" <> _, []}
    end

    Application.put_env(:gsmlg_storage, :s3_bucket, "gsmlg-storage")
    Application.put_env(:gsmlg_storage, :catalog_s3_client, TestCatalogClient)

    TestCatalogClient.mutate_manifest!(
      artifact.storage_ref,
      &Map.put(&1, "checksum", String.duplicate("0", 64))
    )

    for {conn, path} <- routes, do: assert(get(conn, path).status == 503)
    refute_received {:artifact_s3_get, _, _}
  end

  test "empty stored files support full reads and reject ranges", %{conn: conn, user: user} do
    artifact = stored_artifact(user, "")

    for {conn, path} <- download_routes(conn, user, artifact) do
      assert response(get(conn, path), 200) == ""
      assert_received {:artifact_s3_get, _, []}
      invalid = conn |> put_req_header("range", "bytes=0-0") |> get(path)
      assert invalid.status == 416
      assert get_resp_header(invalid, "content-range") == ["bytes */0"]
      refute_received {:artifact_s3_get, _, _}
    end
  end

  test "both routes check ownership before reading storage", %{
    conn: conn,
    user: user
  } do
    outsider = user_fixture(%{email: "outsider@example.test", username: "outsider"})
    other = stored_artifact(outsider, "not yours")

    for {conn, path} <- download_routes(conn, user, other),
        do: assert(get(conn, path).status == 404)

    refute_received {:artifact_s3_get, _, _}
  end

  test "pending downloads retain the session and API error contracts", %{conn: conn, user: user} do
    artifact = stored_artifact(user, "pending")
    artifact |> Ecto.Changeset.change(status: "pending") |> Repo.update!()
    [{session, web_path}, {api, api_path}] = download_routes(conn, user, artifact)
    assert response(get(session, web_path), 404) == "Not found"
    assert %{"code" => "artifact_not_verified"} = json_response(get(api, api_path), 503)
    refute_received {:artifact_s3_get, _, _}
  end

  test "a closed download sink stops the upstream transfer", %{user: user} do
    artifact = stored_artifact(user, :binary.copy("abcd", 50_000))
    start = fn _, 200, 200_000, nil -> :started end

    write = fn :started, _bytes ->
      send(self(), :chunk)
      {:error, :closed}
    end

    assert {:interrupted, :closed, :started} =
             GSMLG.Browser.stream_artifact(user, artifact.id, [], start, write)

    assert_received :chunk
    refute_received :chunk
    assert_received {:artifact_s3_get, _, []}
    refute_received {:artifact_s3_get, _, _}
  end

  test "disabled Browser service renders a fail-closed state", %{conn: conn} do
    Application.put_env(:gsmlg_browser, :enabled, false)
    assert {:ok, view, _html} = live(conn, "/browser")
    assert has_element?(view, "#browser-service-state", "unavailable")
    assert has_element?(view, "#browser-dashboard")
  end

  defp insert_inventory do
    tls_expires_at =
      DateTime.utc_now()
      |> DateTime.add(30, :day)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    node =
      %Node{}
      |> Node.changeset(%{
        commander_id: "browser-host-#{System.unique_integer([:positive])}",
        default_backend: "cloak",
        status: "online",
        limits: %{"max_sessions" => 2},
        metadata: %{
          "manager_status" => "available",
          "agent_version" => "1.2.3",
          "browser_version" => "130.0.1",
          "tls_status" => "verified",
          "tls_expires_at" => tls_expires_at,
          "tls_remaining_seconds" => 30 * 86_400
        }
      })
      |> Repo.insert!()

    profile =
      %Profile{}
      |> Profile.changeset(%{
        node_id: node.id,
        external_id: "profile-#{System.unique_integer([:positive])}",
        name: "Research profile",
        backend: "cloak",
        is_default: true,
        runtime_status: "running",
        automation_status: "available",
        locale: "en-US"
      })
      |> Repo.insert!()

    %{node: node, profile: profile}
  end

  defp download_routes(conn, user, artifact) do
    {:ok, token, _claims} =
      GSMLG.AdminWeb.Guardian.encode_and_sign(user, %{}, token_type: "access")

    api = build_conn() |> put_req_header("authorization", "Bearer #{token}")

    [
      {conn, "/browser/artifacts/#{artifact.id}/content"},
      {api, "/api/browser/artifacts/#{artifact.id}/content"}
    ]
  end

  defp stored_artifact(user, object) do
    %{node: node, profile: profile} = insert_inventory()
    start_artifact_storage_stub!(object)

    job =
      %Job{}
      |> Job.create_changeset(%{
        node_id: node.id,
        profile_id: profile.id,
        workflow: "gemini.deep_research",
        workflow_version: 1,
        status: "completed",
        input: %{},
        output_formats: ["report.markdown", "report.json", "sources.json"],
        idempotency_key: Ecto.UUID.generate(),
        requested_by_actor_id: user.id,
        deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        completed_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    storage_file =
      %StorageFile{}
      |> StorageFile.changeset(%{
        tenant: "browser",
        type: "browser_artifact",
        filename: "large-report.md",
        s3_key: "browser/e2e/#{Ecto.UUID.generate()}",
        content_type: "text/markdown",
        size: byte_size(object),
        checksum: :crypto.hash(:sha256, object) |> Base.encode16(case: :lower)
      })
      |> TestCatalogClient.insert_file!()

    %Artifact{}
    |> Artifact.manifest_changeset(%{
      id: Ecto.UUID.generate(),
      job_id: job.id,
      kind: "report.markdown",
      mime: "text/markdown",
      filename: "large-report.md",
      size: byte_size(object),
      sha256: storage_file.checksum,
      transfer_mode: "signed_upload",
      status: "verified",
      storage_type: "storage",
      storage_ref: storage_file.id,
      verified_at: DateTime.utc_now(),
      ack_status: "acked"
    })
    |> Repo.insert!()
  end

  defp start_artifact_storage_stub!(object) do
    keys = [:s3_bucket, :s3_endpoint]
    original = Map.new(keys, &{&1, Application.fetch_env(:gsmlg_storage, &1)})
    port = available_port()
    plug = {ArtifactS3Stub, %{owner: self(), object: object}}
    start_supervised!({Gaoxy.HTTP, plug: plug, port: port})

    Application.put_env(:gsmlg_storage, :s3_bucket, "gsmlg-storage")
    Application.put_env(:gsmlg_storage, :s3_endpoint, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:gsmlg_storage, key, value)
        {key, :error} -> Application.delete_env(:gsmlg_storage, key)
      end)
    end)
  end

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, active: false)
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp register_browser_agent(node) do
    connection_id = {:browser_live_fixture, node.commander_id}

    {:ok, generation} =
      AgentRegistry.activate_agent(
        node.commander_id,
        self(),
        %{
          protocol_version: 1,
          tls: %{
            "status" => "verified",
            "certificate_expires_at" => node.metadata["tls_expires_at"]
          },
          capability_descriptors: [
            %{
              "id" => "browser.control",
              "version" => 1,
              "backend" => node.default_backend,
              "operations" => ["profiles.list"],
              "limits" => node.limits,
              "workflows" => ["gemini.deep_research/v1", "gemini.youtube_analysis/v1"]
            }
          ]
        },
        connection_id
      )

    on_exit(fn -> AgentRegistry.unregister_agent(node.commander_id, self(), generation) end)
  end

  defp put_live_testing_mode(view, mode) do
    :sys.replace_state(view.pid, fn state ->
      Process.put(:styx_testing, mode)
      state
    end)
  end
end
