# frozen_string_literal: true

require "jekyll"
require "minitest/autorun"
require "tmpdir"
require_relative "../../_plugins/google-scholar-citations"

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

  def test_profile_job_handoff
    input = '{"me:paper":159,"me:other":0,"me:bad":-1,"me:string":"99","other:paper":35}'
    assert_equal({ "me:paper" => 159, "me:other" => 0 }, Scholar.profile_counts("me", input))
    assert_empty Scholar.profile_counts("me", "{}")
    assert_empty Scholar.profile_counts("me", "invalid")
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
