# frozen_string_literal: true

require "jekyll"
require "minitest/autorun"
require "tmpdir"
require_relative "../../_plugins/google-scholar-citations"
require_relative "../scripts/scholar_profile"

# Keep simulated HTTP failures out of the real deployment diagnostics.
Jekyll.logger.log_level = :error

class ScholarCitationsTest < Minitest::Test
  Scholar = Jekyll::ScholarCitations
  Site = Struct.new(:data, :root) do
    def in_dest_dir(file)
      File.join(root, file)
    end

    def in_source_dir(*parts)
      File.join(root, *parts)
    end
  end

  def row(id, count)
    <<~HTML
      <tr class="gsc_a_tr">
        <td><a class="gsc_a_at" href="/citations?hl=en&amp;citation_for_view=#{id}">Article</a></td>
        <td><a class="gsc_a_ac gs_ibl">#{count}</a></td>
      </tr>
    HTML
  end

  def test_uses_the_paper_row_and_full_id_not_the_author_total
    html = "Cited by 9000<table>" + row("me%3Apaper", "159") + row("other:paper", "777") +
           row("me:paper2", "1,203") + row("me:new", "0") + "</table>"
    assert_equal({ "me:paper" => 159, "me:paper2" => 1203, "me:new" => 0 }, Scholar.parse_profile(html, "me"))
  end

  def test_missing_or_bad_data_is_not_zero
    assert_empty Scholar.parse_profile("<title>Access denied</title>", "me")
    assert_empty Scholar.parse_profile(row("me:empty", "") + row("me:bad", "1,2"), "me")
  end

  def test_api_accepts_only_matching_paper_counts_and_discards_metadata
    body = JSON.generate("success" => true, "data" => { "cited_by" => { "total" => 999 },
                         "articles" => [
                           { "citation_id" => "other:paper", "cited_by" => { "value" => 777 } },
                           { "citation_id" => "me:paper", "cited_by" => { "value" => 159, "link" => "ignored" } },
                           { "citation_id" => "me:new", "cited_by" => { "value" => 0 } },
                           { "citation_id" => "me:invalid", "cited_by" => { "value" => -3 } },
                           { "citation_id" => "me:empty" }
                         ] })
    assert_empty ScholarProfile.papers(body.sub('"success":true', '"success":false'), "me")
    assert_empty ScholarProfile.papers('{"success":true,"data":{"articles":null}}', "me")
    records = ScholarProfile.papers(body, "me")
    assert_equal({ "me:paper" => 159, "me:new" => 0 }, records.transform_values { |r| r["citations"] })
    assert_equal %w[citations updated_at], records["me:paper"].keys.sort
    assert_empty ScholarProfile.papers('{"error":"quota"}', "me")
    assert_empty ScholarProfile.papers('{"articles":null}', "me")
    previous = ENV["SCHOLAR_SNAPSHOT"]
    begin
      ENV["SCHOLAR_SNAPSHOT"] = JSON.generate("papers" => records)
      Dir.mktmpdir do |root|
        site = Site.new({}, root)
        assert_equal "159", render(site)
        assert_equal "0", render(site, "new")
      end
    ensure
      ENV["SCHOLAR_SNAPSHOT"] = previous
    end
  end

  def test_sync_preserves_observation_time_and_rejects_an_older_replay
    Dir.mktmpdir do |root|
      newer = { "citations" => 159, "updated_at" => "2025-01-02T00:00:00Z" }
      older = { "citations" => 55, "updated_at" => "2025-01-01T00:00:00Z" }
      snapshot = JSON.generate("papers" => { "me:paper" => newer, "me:bad" => newer.merge("citations" => "NaN") })
      submitted = Scholar.read_snapshot(snapshot)
      assert_equal({ "me:paper" => newer }, submitted)
      site = Site.new({ "citations" => { "api" => submitted } }, root)
      assert_equal "159", render(site)
      Jekyll::Hooks.trigger(:site, :post_write, site)
      assert_equal submitted, Scholar.restore(site)
      replay = Site.new({ "citations" => { "api" => { "me:paper" => older } } }, root)
      assert_equal "159", render(replay)
    end
  end

  def test_initial_build_and_invalid_snapshot_use_verified_seed
    Dir.mktmpdir do |root|
      seed = { "me:paper" => { "citations" => 159, "updated_at" => "2025-01-01T00:00:00Z" } }
      [nil, "not JSON", '{"papers":{"me:paper":{"citations":-1,"updated_at":"2026-01-01T00:00:00Z"}}}'].each do |raw|
        site = Site.new({ "citations" => { "profiles" => { "me" => {} }, "papers" => seed } }, root)
        File.write(site.in_dest_dir(Scholar::SNAPSHOT), raw) if raw
        assert_equal "159", render(site)
      end
    end
  end

  def render(site, paper = "paper")
    tag = Liquid::Template.parse("{% google_scholar_citations user paper %}")
    tag.render!({ "user" => "me", "paper" => paper }, registers: { site: site })
  end

  def test_failed_next_build_preserves_count_and_timestamp
    Dir.mktmpdir do |root|
      seed = { "me:paper" => { "citations" => 56, "updated_at" => "2025-01-01T00:00:00Z" } }
      live = { "me:paper" => 159 }
      site = Site.new({ "citations" => { "profiles" => { "me" => live }, "papers" => seed } }, root)
      assert_equal "159", render(site)
      live.clear
      assert_equal "159", render(site)
      Jekyll::Hooks.trigger(:site, :post_write, site)
      snapshot = site.in_dest_dir(Scholar::SNAPSHOT)
      published = File.read(snapshot)
      assert_equal 159, JSON.parse(published).dig("papers", "me:paper", "citations")
      Dir.mkdir(site.in_source_dir(".last-published"))
      File.rename(snapshot, site.in_source_dir(".last-published", Scholar::SNAPSHOT))

      denied = Object.new
      def denied.open(*)
        raise OpenURI::HTTPError.new("403 Forbidden", nil)
      end
      blocked = Scholar.fetch_profile("me", client: denied)
      assert_empty blocked
      next_site = Site.new({ "citations" => { "profiles" => { "me" => blocked }, "papers" => seed } }, root)
      assert_equal "159", render(next_site)
      assert_equal "unavailable", render(next_site, "pap")
      Jekyll::Hooks.trigger(:site, :post_write, next_site)
      assert_equal published, File.read(snapshot)
    end
  end
end
