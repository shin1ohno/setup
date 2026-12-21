# frozen_string_literal: true
#
# Runs bin/lint-cookbooks of the tree under test on a synthetic tree, or on the
# repository with some files replaced. The linter takes its root from its own
# path, so each tree gets a copy of it.
require_relative "helper"

module LintTree
  OWNED = %w[roles lib/fleet fleet converge.rb config/host-leak-baseline.json pve].freeze

  # Findings of one check on a tree that holds only `files` ({path => text}):
  # ["path:line", ...], sorted. The other checks miss their files there.
  def self.synthetic(check, files, env = {})
    messages(check, files, env).map { |m| m[/\A[^:]+:\d+/] }.sort
  end

  def self.messages(check, files, env = {})
    Dir.mktmpdir("fleet-lint") do |dir|
      FleetTest.write_files(dir, { "config/host-leak-baseline.json" => "{\"leaks\": []}\n" }.merge(files).compact)
      run(dir, env: env)[0].lines.map(&:strip).select { |l| l.end_with?("(check #{check})") }
    end
  end

  GIT_ENV = { "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null", "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.invalid",
              "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.invalid" }.freeze

  def self.git(dir, *args)
    out, status = Open3.capture2e(GIT_ENV, "git", "-C", dir, *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?
  end

  # The output of the linter with --base `rev` on a repository of two commits,
  # each given as {path => text}.
  def self.two_commits(first, second, rev: "HEAD^1")
    Dir.mktmpdir("fleet-lint") do |dir|
      git(dir, "init", "--quiet")
      [first, second].each do |files|
        FleetTest.write_files(dir, files)
        git(dir, "add", "--all")
        git(dir, "commit", "--quiet", "--allow-empty", "--message", "c")
      end
      run(dir, "--base", rev)[0]
    end
  end

  # [output, success?] on the repository, with the owned paths from the tree
  # under test; the block edits the copy.
  def self.repository
    Dir.mktmpdir("fleet-lint") do |dir|
      link = lambda do |rel|
        Dir.children("#{FleetTest::REPO}/#{rel}").each do |name|
          path = "#{rel}#{name}"
          next if %w[.git bin].include?(path) || OWNED.include?(path)
          if OWNED.any? { |o| o.start_with?("#{path}/") }
            FileUtils.mkdir_p("#{dir}/#{path}")
            link.call("#{path}/")
          else
            File.symlink("#{FleetTest::REPO}/#{path}", "#{dir}/#{path}")
          end
        end
      end
      link.call("")
      OWNED.each { |o| FileUtils.cp_r("#{FleetTest::ROOT}/#{o}", "#{dir}/#{o}") }
      yield dir if block_given?
      run(dir)
    end
  end

  def self.run(dir, *args, env: {})
    FileUtils.mkdir_p("#{dir}/bin")
    FileUtils.cp("#{FleetTest::ROOT}/bin/lint-cookbooks", "#{dir}/bin/lint-cookbooks")
    out, status = Open3.capture2e(env, RbConfig.ruby, "#{dir}/bin/lint-cookbooks", *args)
    raise "the linter crashed:\n#{out}" unless out.include?("recipes scanned") || out.start_with?("lint-cookbooks: ")
    [out, status.success?]
  end

  def self.append(path, text)
    File.write(path, File.read(path) + text)
  end
end
