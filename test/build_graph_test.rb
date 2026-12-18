# frozen_string_literal: true

# Tests for scripts/build-graph.rb, the member link-graph generator.
# Run: ruby test/build_graph_test.rb   (stdlib minitest, no bundle needed)

require "minitest/autorun"
require "tmpdir"
require "json"
require "fileutils"
require_relative "../scripts/build-graph"

class BuildGraphTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("build-graph")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def write(rel, text)
    path = File.join(@dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def build(**kw)
    BuildGraph::Builder.new(root: @dir, member: "m1", org: "acme", baseurl: "/m1", **kw).run.to_h
  end

  def edges(graph, type)
    graph["edges"].select { |e| e["type"] == type }.map { |e| [e["source"], e["target"]] }
  end

  def issues(graph, type)
    graph["issues"].select { |i| i["type"] == type }
  end

  # A flat member: folders per section, relative .md links, a section index page.
  def flat_member
    write("_config.yml", "baseurl: /m1\nexclude:\n  - CLAUDE.md\n  - drafts/\n")
    write("CLAUDE.md", "# agent notes\n[x](history/a.md)\n")
    write("drafts/wip.md", "---\ntitle: WIP\ncategory: History\n---\n")
    write("history/index.md", "---\ntitle: History\ncategory: History\n---\n[A](a.md)\n")
    write("history/a.md", "---\ntitle: A\ncategory: History\n---\nSee [B](b.md) and [P](../people/p.md#early-life).\n")
    write("history/b.md", "---\ntitle: B\ncategory: History\ntags: [war, empire]\n---\nBack to [A](./a.md). Missing [Z](z.md).\n```\n[not a link](nowhere.md)\n```\n")
    write("people/p.md", "---\ntitle: P\ncategory: People\n---\nNo links. Source: [W](https://en.wikipedia.org/wiki/P).\n")
    write("people/q.md", "---\ntitle: Q\ncategory: People\n---\nNobody links here.\n")
  end

  def test_relative_links_sections_and_excludes
    flat_member
    g = build
    ids = g["nodes"].map { |n| n["id"] }
    assert_includes ids, "/history/a/"
    refute ids.any? { |i| i.include?("claude") || i.include?("drafts") }, "excluded files must not become nodes"

    links = edges(g, "links_to")
    assert_includes links, ["/history/a/", "/history/b/"]
    assert_includes links, ["/history/a/", "/people/p/"]
    assert_includes links, ["/history/b/", "/history/a/"]
    assert_includes links, ["/history/", "/history/a/"]

    sec = edges(g, "in_section")
    assert_includes sec, ["/history/a/", "/history/"], "a section page is used as the section node"
    assert_includes sec, ["/people/p/", "section:people"], "a section without a page gets a synthetic node"

    assert_equal [{ "type" => "broken", "source" => "/history/b/", "target" => "z.md" }], issues(g, "broken")
    assert_equal ["/people/q/"], issues(g, "orphan").map { |i| i["source"] }
  end

  def test_fenced_code_is_not_scanned
    flat_member
    g = build
    refute g["issues"].any? { |i| i["target"] == "nowhere.md" }
  end

  def test_sources_counted_by_domain
    flat_member
    assert_equal [{ "domain" => "en.wikipedia.org", "count" => 1 }], build["sources"]
  end

  # A news-layout member: _posts with permalinks, Liquid and bare root links.
  def news_member
    write("_config.yml", "baseurl: /m1\n")
    write("_posts/people/2008-01-01-index.md",
          "---\nlayout: section\ntitle: People\ncategories: [People]\npermalink: /news/people/\n---\n")
    write("_posts/people/2008-05-01-a.md",
          "---\ntitle: A\ncategories: [People]\npermalink: /news/people/a/\nrelated: [b]\nsee_also: [m2/news/people/x/]\n---\n" \
          "[B]({{ '/news/people/b/' | relative_url }}) [B again](/news/people/b/) [same](/m1/news/people/b/)\n" \
          "[Next](https://github.com/acme/m3) [hub](https://acme.github.io/lineage/) [m4](https://acme.github.io/m4/news/x/)\n")
    write("_posts/people/2008-06-01-b.md",
          "---\ntitle: B\ncategories: [People]\npermalink: /news/people/b/\n---\n[gone](/news/people/nope/)\n")
  end

  def test_liquid_and_bare_root_links
    news_member
    g = build
    assert_includes edges(g, "links_to"), ["/news/people/a/", "/news/people/b/"]
    weight = g["edges"].find { |e| e["type"] == "links_to" && e["source"] == "/news/people/a/" }["weight"]
    assert_equal 3, weight, "all three spellings of the same link count"
    assert_equal ["/news/people/b/", "/news/people/nope/"], issues(g, "missing_baseurl").map { |i| i["target"] }.sort
    assert_equal ["/news/people/nope/"], issues(g, "broken").map { |i| i["target"] }
  end

  def test_related_and_cross_member_edges
    news_member
    g = build(roster: %w[m1 m2 m3 m4])
    assert_includes edges(g, "related"), ["/news/people/a/", "/news/people/b/"]
    see = edges(g, "see_also")
    assert_includes see, ["/news/people/a/", "member:m2:/news/people/x/"]
    assert_includes see, ["/news/people/a/", "member:m3"]
    assert_includes see, ["/news/people/a/", "member:m4:/news/x/"]
    assert_equal %w[m2 m3 m4], g["members"]
    assert_includes g["sources"].map { |s| s["domain"] }, "acme.github.io", "a hub page is a source, not a member"
  end

  def test_without_roster_github_io_links_are_sources
    news_member
    g = build
    refute_includes g["members"], "m4"
    assert_includes g["members"], "m3", "github.com/<org>/<repo> is always a member"
  end

  def test_output_is_deterministic_and_written_only_on_change
    news_member
    out = File.join(@dir, "assets", "data", "graph.json")
    assert_equal 0, BuildGraph.main(["--root", @dir, "--quiet"])
    first = File.read(out)
    mtime = File.mtime(out)
    sleep 0.01
    assert_equal 0, BuildGraph.main(["--root", @dir, "--quiet"])
    assert_equal first, File.read(out)
    assert_equal mtime, File.mtime(out), "an unchanged graph is not rewritten"
    data = JSON.parse(first)
    assert_equal "graph/v1", data["schema"]
    refute first.include?("generated_at")
  end

  def test_check_mode_fails_on_broken_links_and_writes_nothing
    news_member
    assert_equal 1, BuildGraph.main(["--root", @dir, "--check", "--quiet"])
    refute File.exist?(File.join(@dir, "assets", "data", "graph.json"))
  end

  def test_missing_root_is_usage_error
    assert_equal 2, BuildGraph.main(["--root", File.join(@dir, "absent"), "--quiet"])
  end
end
