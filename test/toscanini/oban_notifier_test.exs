defmodule Toscanini.ObanNotifierTest do
  use Toscanini.DataCase, async: false

  alias Toscanini.{ObanNotifier, Pipeline, Repo}

  defp pipeline(status) do
    %Pipeline{
      id: Ecto.UUID.generate(),
      content_type: "youtube",
      collector: "youtube",
      status: status,
      current_step: "transcribe"
    }
    |> Repo.insert!()
  end

  defp job(pipeline_id) do
    %Oban.Job{
      id: 42,
      worker: "Toscanini.Workers.TranscribeWorker",
      args: %{"pipeline_id" => pipeline_id},
      attempt: 3,
      max_attempts: 3,
      errors: []
    }
  end

  test "pipeline running vira failed com o erro do job" do
    p = pipeline("running")
    assert ObanNotifier.close_pipeline(job(p.id), "whisper worker exited with code 1") == :closed

    p = Repo.get!(Pipeline, p.id)
    assert p.status == "failed"
    assert p.current_step == "transcribe"
    assert p.error =~ "TranscribeWorker: whisper worker exited with code 1"
    assert p.error =~ "3/3"
  end

  test "pipeline retrying também é fechado" do
    p = pipeline("retrying")
    assert ObanNotifier.close_pipeline(job(p.id), "x") == :closed
    assert Repo.get!(Pipeline, p.id).status == "failed"
  end

  test "não mexe em pipeline já fechado, terminado ou estacionado" do
    for status <- ~w(failed done parked) do
      p = pipeline(status)
      assert ObanNotifier.close_pipeline(job(p.id), "x") == :noop
      assert Repo.get!(Pipeline, p.id).status == status
    end
  end

  test "job sem pipeline ou com pipeline inexistente não faz nada" do
    assert ObanNotifier.close_pipeline(%{job(nil) | args: %{}}, "x") == :noop
    assert ObanNotifier.close_pipeline(job(Ecto.UUID.generate()), "x") == :noop
  end
end
