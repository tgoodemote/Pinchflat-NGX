defmodule PinchflatWeb.Api.SourceManagementController do
  @moduledoc """
  Opt-in lifecycle and settings controls for existing sources.

  Deletion keeps downloaded files unless `delete_files=true` is explicitly
  supplied. Destructive operations are queued through the same context
  functions as the browser UI so locking, watch protection and audit history
  remain authoritative.
  """
  use PinchflatWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias OpenApiSpex.Schema
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias PinchflatWeb.Schemas

  @mutable_fields ~w(
    media_profile_id index_frequency_minutes fast_index retention_period_days
    download_cutoff_date download_cutoff_days download_subdirectory
  )
  @actions ~w(start pause resume stop delete)

  plug :require_active_source when action in [:start, :pause, :resume, :stop]
  tags(["Sources"])

  operation(:show,
    operation_id: "Api.SourceManagementController.show",
    summary: "Get source",
    description: "Returns one active source including its settings and status fields",
    parameters: [id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true]],
    responses: [
      ok: {"Source details", "application/json", Schemas.Source},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def show(conn, %{"id" => id}) do
    source = Sources.get_source!(id)
    if source.marked_for_deletion_at, do: raise(Ecto.NoResultsError, queryable: Source)
    json(conn, Sources.preload_api_assocs(source))
  end

  operation(:update,
    operation_id: "Api.SourceManagementController.update",
    summary: "Update approved source settings",
    description:
      "Updates a conservative allowlist of existing source settings. Unknown, read-only and lifecycle fields are rejected; use pause/resume/stop actions for state changes.",
    parameters: [id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true]],
    request_body: {"Approved source settings", "application/json", Schemas.UpdateSourceRequest},
    responses: [
      ok: {"Source updated", "application/json", Schemas.Source},
      unprocessable_entity:
        {"Invalid settings or disallowed fields", "application/json", Schemas.ValidationErrorResponse},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def update(conn, %{"id" => id, "source" => params}) when is_map(params) do
    source = active_source!(id)

    case validate_patch(params) do
      {:ok, attrs} ->
        case Sources.update_source(source, attrs) do
          {:ok, updated} ->
            json(conn, Sources.preload_api_assocs(updated))

          {:error, changeset} ->
            conn |> put_status(:unprocessable_entity) |> json(%{errors: format_changeset_errors(changeset)})
        end

      {:error, errors} ->
        conn |> put_status(:unprocessable_entity) |> json(%{errors: errors})
    end
  end

  def update(conn, _params),
    do: conn |> put_status(:unprocessable_entity) |> json(%{errors: %{source: ["must be an object"]}})

  operation(:delete,
    operation_id: "Api.SourceManagementController.delete",
    summary: "Delete source",
    description:
      "Queues source deletion. Downloaded files are kept unless delete_files=true. Returns 202 with the marked source and deletion history handles the removal asynchronously.",
    parameters: [
      id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true],
      delete_files: [
        in: :query,
        description: "Also delete downloaded media files (default false)",
        schema: %Schema{type: :boolean, default: false}
      ]
    ],
    responses: [
      accepted: {"Deletion queued", "application/json", Schemas.Source},
      conflict: {"Watch-protected source", "application/json", Schemas.ActionErrorResponse},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def delete(conn, %{"id" => id} = params) do
    source = Sources.get_source!(id)
    if source.marked_for_deletion_at, do: raise(Ecto.NoResultsError, queryable: Source)
    delete_files = params["delete_files"] in [true, "true"]

    case Sources.delete_selected_sources([to_string(source.id)], delete_files: delete_files) do
      {:ok, [deleted]} ->
        conn |> put_status(:accepted) |> json(deleted)

      {:error, :watch_protected} ->
        conn |> put_status(:conflict) |> json(%{error: "Source is protected by watch history and cannot be deleted"})

      {:error, :invalid_selection} ->
        raise Ecto.NoResultsError, queryable: Source

      {:error, reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "Source could not be deleted: #{inspect(reason)}"})
    end
  end

  operation(:pause,
    operation_id: "Api.SourceManagementController.pause",
    summary: "Pause source downloads",
    description: "Disables future downloads and cancels queued/running downloads while keeping monitoring and files.",
    parameters: [id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true]],
    responses: [
      ok: {"Downloads paused", "application/json", Schemas.Source},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def pause(conn, _params), do: lifecycle(conn, &Sources.pause_selected_sources/1)

  operation(:resume,
    operation_id: "Api.SourceManagementController.resume",
    summary: "Resume source downloads",
    description:
      "Enables downloads and queues pending downloads when monitoring is enabled. Does not change the source's monitoring setting.",
    parameters: [id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true]],
    responses: [
      ok: {"Downloads resumed", "application/json", Schemas.Source},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def resume(conn, _params), do: lifecycle(conn, &Sources.resume_selected_sources/1)

  operation(:stop,
    operation_id: "Api.SourceManagementController.stop",
    summary: "Stop source monitoring and downloads",
    description:
      "Disables both monitoring and downloads, cancelling queued/running downloads. Existing files are preserved.",
    parameters: [id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true]],
    responses: [
      ok: {"Monitoring and downloads stopped", "application/json", Schemas.Source},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def stop(conn, _params), do: lifecycle(conn, &Sources.stop_selected_sources/1)

  operation(:start,
    operation_id: "Api.SourceManagementController.start",
    summary: "Start source monitoring and downloads",
    description:
      "Re-enables monitoring and downloads on a stopped source, then enqueues pending downloads. Existing files are preserved.",
    parameters: [id: [in: :path, description: "Source ID", schema: %Schema{type: :integer}, required: true]],
    responses: [
      ok: {"Source started", "application/json", Schemas.Source},
      not_found: {"Source not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def start(conn, _params), do: lifecycle(conn, &Sources.start_selected_sources/1)

  defp lifecycle(conn, fun) do
    case fun.([to_string(conn.assigns.active_source.id)]) do
      {:ok, [updated]} -> json(conn, Sources.preload_api_assocs(updated))
      {:error, :invalid_selection} -> raise Ecto.NoResultsError, queryable: Source
      {:error, reason} -> conn |> put_status(:conflict) |> json(%{error: "Source action failed: #{inspect(reason)}"})
    end
  end

  operation(:bulk,
    operation_id: "Api.SourceManagementController.bulk",
    summary: "Apply a lifecycle action to several sources",
    description:
      "start, pause, resume, stop or delete 1–500 source IDs atomically. Deletion keeps files unless delete_files=true. Returns accepted changes with per-source outcomes for invalid IDs.",
    request_body:
      {"Bulk action: action plus source_ids (1–500 integers) and optional boolean delete_files", "application/json",
       %Schema{
         type: :object,
         required: [:action, :source_ids],
         properties: %{
           action: %Schema{type: :string, enum: ["pause", "resume", "stop", "delete"]},
           source_ids: %Schema{type: :array, items: %Schema{type: :integer}},
           delete_files: %Schema{type: :boolean, default: false}
         }
       }},
    responses: [
      ok: {"Actions accepted; data contains changed sources", "application/json", Schemas.ActionResponse},
      unprocessable_entity: {"Invalid request; nothing changed", "application/json", Schemas.ValidationErrorResponse},
      conflict: {"Watch-protected deletion; nothing changed", "application/json", Schemas.ActionErrorResponse}
    ]
  )

  def bulk(conn, %{"action" => action, "source_ids" => ids} = params) when is_list(ids) and action in @actions do
    with true <- ids != [] and length(ids) <= 500 and Enum.all?(ids, &is_integer/1),
         true <- action != "delete" or is_boolean(Map.get(params, "delete_files", false)) do
      unique_ids = ids |> Enum.uniq() |> Enum.map(&Integer.to_string/1)

      result =
        case action do
          "start" -> Sources.start_selected_sources(unique_ids)
          "pause" -> Sources.pause_selected_sources(unique_ids)
          "resume" -> Sources.resume_selected_sources(unique_ids)
          "stop" -> Sources.stop_selected_sources(unique_ids)
          "delete" -> Sources.delete_selected_sources(unique_ids, delete_files: Map.get(params, "delete_files", false))
        end

      case result do
        {:ok, sources} ->
          json(conn, %{message: "#{action} accepted for #{length(sources)} source(s)", action: action, data: sources})

        {:error, :watch_protected} ->
          conn
          |> put_status(:conflict)
          |> json(%{error: "Selection contains a source protected by watch history; nothing was changed"})

        {:error, :invalid_selection} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{errors: %{source_ids: ["must contain 1–500 existing, available source IDs"]}})

        {:error, reason} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{errors: %{sources: ["action failed: #{inspect(reason)}; nothing was changed"]}})
      end
    else
      _ ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{errors: %{source_ids: ["must contain 1–500 integer IDs; delete_files must be boolean"]}})
    end
  end

  def bulk(conn, _params),
    do:
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{
        errors: %{
          action: ["must be start, pause, resume, stop or delete"],
          source_ids: ["must be a non-empty list of 1–500 integers"]
        }
      })

  defp validate_patch(params) do
    allowed = Map.take(params, @mutable_fields)
    unknown = Map.keys(params) -- @mutable_fields

    cond do
      unknown != [] ->
        {:error, %{source: ["disallowed fields: #{Enum.join(Enum.sort(unknown), ", ")}"]}}

      map_size(allowed) == 0 ->
        {:error, %{source: ["must include at least one approved setting: #{Enum.join(@mutable_fields, ", ")}"]}}

      true ->
        {:ok, allowed}
    end
  end

  defp active_source!(id) do
    source = Sources.get_source!(id)
    if source.marked_for_deletion_at, do: raise(Ecto.NoResultsError, queryable: Source)
    source
  end

  defp require_active_source(conn, _opts), do: assign(conn, :active_source, active_source!(conn.params["id"]))

  defp format_changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%\{(\w+)\}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
