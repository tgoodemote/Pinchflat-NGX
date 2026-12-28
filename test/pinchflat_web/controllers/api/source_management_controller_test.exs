defmodule PinchflatWeb.Api.SourceManagementControllerTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources

  describe "GET /api/sources/:id" do
    test "returns one source", %{conn: conn} do
      source = source_fixture()
      response = conn |> get("/api/sources/#{source.id}") |> json_response(200)
      assert response["id"] == source.id
    end

    test "returns 404 for an unknown source", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, "/api/sources/999999") end
    end
  end

  describe "PATCH /api/sources/:id" do
    test "updates approved settings with normal validation", %{conn: conn} do
      source = source_fixture()
      profile = media_profile_fixture(%{name: "API profile"})

      response =
        conn
        |> patch("/api/sources/#{source.id}", %{source: %{media_profile_id: profile.id, fast_index: true}})
        |> json_response(200)

      assert response["media_profile_id"] == profile.id
      assert response["fast_index"] == true
    end

    test "rejects lifecycle fields and unknown fields without changing anything", %{conn: conn} do
      source = source_fixture(enabled: true, download_media: true)

      for params <- [
            %{enabled: false},
            %{download_media: false},
            %{marked_for_deletion_at: "2026-01-01T00:00:00Z"},
            %{unknown: "x"}
          ] do
        response = conn |> patch("/api/sources/#{source.id}", %{source: params}) |> json_response(422)
        assert [message] = response["errors"]["source"]
        assert message =~ "disallowed fields"
      end

      reloaded = Sources.get_source!(source.id)
      assert reloaded.enabled and reloaded.download_media
    end

    test "requires a non-empty approved settings object", %{conn: conn} do
      source = source_fixture()
      response = conn |> patch("/api/sources/#{source.id}", %{source: %{}}) |> json_response(422)
      assert response["errors"]["source"] != []
    end
  end

  describe "source lifecycle actions" do
    test "pause keeps monitoring on but disables downloads", %{conn: conn} do
      source = source_fixture(enabled: true, download_media: true)
      response = conn |> post("/api/sources/#{source.id}/actions/pause") |> json_response(200)
      assert response["id"] == source.id
      updated = Sources.get_source!(source.id)
      assert updated.enabled
      refute updated.download_media
    end

    test "resume re-enables downloads", %{conn: conn} do
      source = source_fixture(enabled: true, download_media: false)
      response = conn |> post("/api/sources/#{source.id}/actions/resume") |> json_response(200)
      assert response["id"] == source.id
      assert Sources.get_source!(source.id).download_media
    end

    test "start re-enables monitoring and downloads on a stopped source", %{conn: conn} do
      source = source_fixture(enabled: false, download_media: false)
      response = conn |> post("/api/sources/#{source.id}/actions/start") |> json_response(200)
      assert response["id"] == source.id
      updated = Sources.get_source!(source.id)
      assert updated.enabled
      assert updated.download_media
    end

    test "stop disables monitoring and downloads", %{conn: conn} do
      source = source_fixture(enabled: true, download_media: true)
      conn |> post("/api/sources/#{source.id}/actions/stop") |> json_response(200)
      updated = Sources.get_source!(source.id)
      refute updated.enabled
      refute updated.download_media
    end
  end

  describe "DELETE /api/sources/:id" do
    test "marks the source for deletion and keeps files by default", %{conn: conn} do
      source = source_fixture()
      response = conn |> delete("/api/sources/#{source.id}") |> json_response(202)
      assert response["id"] == source.id
      assert Sources.get_source!(source.id).marked_for_deletion_at
    end
  end

  describe "POST /api/sources/actions" do
    test "pauses several sources atomically", %{conn: conn} do
      first = source_fixture(download_media: true)
      second = source_fixture(download_media: true)

      response =
        conn
        |> post("/api/sources/actions", %{action: "pause", source_ids: [first.id, second.id]})
        |> json_response(200)

      assert response["action"] == "pause"
      assert length(response["data"]) == 2
      refute Sources.get_source!(first.id).download_media
      refute Sources.get_source!(second.id).download_media
    end

    test "starts stopped sources in bulk", %{conn: conn} do
      first = source_fixture(enabled: false, download_media: false)
      second = source_fixture(enabled: false, download_media: false)

      response =
        conn
        |> post("/api/sources/actions", %{action: "start", source_ids: [first.id, second.id]})
        |> json_response(200)

      assert response["action"] == "start"
      reloaded_first = Sources.get_source!(first.id)
      reloaded_second = Sources.get_source!(second.id)
      assert reloaded_first.enabled and reloaded_first.download_media
      assert reloaded_second.enabled and reloaded_second.download_media
    end

    test "rejects empty selections and unknown actions", %{conn: conn} do
      assert conn |> post("/api/sources/actions", %{action: "pause", source_ids: []}) |> json_response(422)

      assert build_conn()
             |> post("/api/sources/actions", %{action: "destroy_everything", source_ids: [1]})
             |> json_response(422)
    end
  end
end
