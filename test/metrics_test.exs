defmodule OpenPlaatoKeg.MetricsTest do
  use ExUnit.Case

  alias OpenPlaatoKeg.Metrics
  alias OpenPlaatoKeg.Models.AirlockData
  alias OpenPlaatoKeg.Models.DataLog

  @registry :metrics_test_registry
  @airlock_max_age_seconds 900

  setup_all do
    {:ok, _} = Application.ensure_all_started(:prometheus)
    :ok
  end

  setup do
    clear_registry()
    Metrics.init(@registry)
    open_storage()
    reset_throttle()
    :ok
  end

  test "exposes fresh temperature and bubbles per minute for an airlock" do
    record_airlock_update("fermenter", temperature: "20.5", bubbles_per_min: "12.3")

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    assert scrape =~ ~s(plaato_airlock_temperature{id="fermenter"} 20.5)
    assert scrape =~ ~s(plaato_airlock_bubbles_per_min{id="fermenter"} 12.3)
  end

  test "exposes each airlock with its own id label" do
    record_airlock_update("primary", temperature: "18.0")
    record_airlock_update("secondary", temperature: "19.5")

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    assert scrape =~ ~s(plaato_airlock_temperature{id="primary"} 18.0)
    assert scrape =~ ~s(plaato_airlock_temperature{id="secondary"} 19.5)
  end

  test "skips missing and non numeric airlock values" do
    record_airlock_update("fermenter", temperature: "20.5", grainfather_enabled: "true")

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    assert scrape =~ ~s(plaato_airlock_temperature{id="fermenter"} 20.5)
    refute scrape =~ "plaato_airlock_bubbles_per_min{"
    refute scrape =~ "grainfather_enabled"
  end

  test "keeps publishing keg metrics to the same registry" do
    record_airlock_update("fermenter", temperature: "20.5")
    Metrics.publish("keg-id", [keg_temperature: "4.5", is_pouring: "false"], @registry)

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    assert scrape =~ ~s(plaato_keg{id="keg-id",type="keg_temperature"} 4.5)
    assert scrape =~ ~s(plaato_airlock_temperature{id="fermenter"} 20.5)
  end

  test "keeps airlock metrics while the last update is within the freshness window" do
    record_airlock_update("fermenter", temperature: "20.5")
    rewind_last_update("fermenter", @airlock_max_age_seconds - 1)

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    assert scrape =~ ~s(plaato_airlock_temperature{id="fermenter"} 20.5)
  end

  test "hides airlock metrics when the last update is older than the freshness window" do
    record_airlock_update("fermenter", temperature: "20.5")

    assert Metrics.scrape_data(:prometheus_text_format, @registry) =~
             ~s(plaato_airlock_temperature{id="fermenter"})

    rewind_last_update("fermenter", @airlock_max_age_seconds + 1)

    refute Metrics.scrape_data(:prometheus_text_format, @registry) =~
             ~s(plaato_airlock_temperature{id="fermenter"})
  end

  test "exposes airlock metrics again after a new update" do
    record_airlock_update("fermenter", temperature: "20.5")
    rewind_last_update("fermenter", @airlock_max_age_seconds + 1)

    refute Metrics.scrape_data(:prometheus_text_format, @registry) =~
             ~s(plaato_airlock_temperature{id="fermenter"})

    record_airlock_update("fermenter", temperature: "21.0")

    assert Metrics.scrape_data(:prometheus_text_format, @registry) =~
             ~s(plaato_airlock_temperature{id="fermenter"} 21.0)
  end

  test "does not expose airlocks without a recorded update" do
    AirlockData.publish("fermenter", temperature: "20.5")

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    refute scrape =~ ~s(plaato_airlock_temperature{id="fermenter"})
  end

  test "scraping does not fail when airlock storage is unavailable" do
    :dets.close(:airlock_data)

    scrape = Metrics.scrape_data(:prometheus_text_format, @registry)

    assert is_binary(scrape)
    refute scrape =~ "plaato_airlock_temperature{"
  end

  defp record_airlock_update(id, fields) do
    AirlockData.publish(id, fields)

    DataLog.log(
      :airlock,
      id,
      Map.new(fields, fn {key, value} -> {to_string(key), value} end)
    )
  end

  defp rewind_last_update(id, seconds_ago) do
    :ets.insert(:data_log_throttle, {{:airlock, id}, System.system_time(:second) - seconds_ago})
  end

  defp open_storage do
    :dets.close(:airlock_data)
    :dets.close(:data_log)

    dir = Path.join(System.tmp_dir!(), "metrics_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    {:ok, _} =
      :dets.open_file(:airlock_data, file: String.to_charlist(Path.join(dir, "airlocks.dets")))

    {:ok, _} =
      :dets.open_file(:data_log, file: String.to_charlist(Path.join(dir, "data_log.dets")))

    on_exit(fn ->
      :dets.close(:airlock_data)
      :dets.close(:data_log)
      File.rm_rf(dir)
      clear_registry()
    end)
  end

  defp reset_throttle do
    case :ets.whereis(:data_log_throttle) do
      :undefined -> DataLog.init_throttle()
      _table -> :ets.delete_all_objects(:data_log_throttle)
    end
  end

  defp clear_registry do
    Prometheus.Registry.clear(@registry)
  catch
    :exit, _ -> :ok
  end
end
