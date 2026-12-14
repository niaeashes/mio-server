require "yaml"
require "date"
require "fileutils"
require "time"

module Mio
  # Documents: Markdown files, which are the original. The DB only knows
  # which task wrote which file. The family may edit, delete, add or move
  # files by hand; everything is read afresh each time, nothing is cached.
  #
  # The directory a document is in is its state, as far as checking it for
  # prompt injection goes (the check itself is not here yet):
  #   unchecked/   came from outside (a task's result); not checked yet
  #   checked/     passed the check
  #   quarantine/  caught by the check: the inside never reads it
  # A file the family put somewhere by hand has the state of that place.
  #
  # A task's result is written to unchecked/ as "YYYY-MM-DD-NNNN.md" (the
  # day and the task id):
  #   ---
  #   task: 12
  #   origin: research   (where it came from)
  #   question: ...      (the task as it went out; nothing about the family)
  #   created_at: ...
  #   sources: [...]
  #   ---
  #   # title
  #   ## Conclusion
  #   ...
  #
  # Whoever shows or reads a document that is not checked must treat it as
  # untrusted.
  class Documents
    STATES = %w[unchecked checked quarantine].freeze
    STATE_WORDS = { "unchecked" => "unchecked", "checked" => "checked", "quarantine" => "quarantined" }.freeze
    # Names that may be opened: no "/", no leading ".", nothing but these.
    NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]*\.md\z/
    CONCLUSION_CHARS = 600

    attr_reader :dir

    def initialize(dir)
      @dir = dir
    end

    def self.name_for(task_id, time) = format("%s-%04d.md", time.strftime("%Y-%m-%d"), task_id)

    def dir_for(state) = File.join(@dir, state)

    # Moves the research notes of before documents (data/reports/*.md) to
    # unchecked/, once: the old directory is removed when nothing is left.
    # A name already taken is left where it is. Returns the names moved.
    def migrate(from, logger: nil)
      return [] unless File.directory?(from) && !File.symlink?(from)
      FileUtils.mkdir_p(dir_for("unchecked"))
      moved = Dir.children(from).sort.filter_map do |name|
        src = File.join(from, name)
        dst = File.join(dir_for("unchecked"), name)
        next if !name.end_with?(".md") || File.symlink?(src) || !File.file?(src) || File.exist?(dst)
        FileUtils.mv(src, dst)
        name
      end
      logger&.info("moved #{moved.size} research notes from #{from} to #{dir_for("unchecked")}") unless moved.empty?
      left = Dir.children(from)
      if left.empty?
        Dir.rmdir(from)
      else
        logger&.warn("#{from} still has #{left.size} files that were not moved (names already in use, or not notes)")
      end
      moved
    end

    # Writes a task's result to unchecked/ and returns its file name.
    # Written to a temporary file first, then renamed, so a half-written
    # document is never read.
    def write(task_id:, question:, markdown:, sources:, origin: "research", time: Time.now)
      dir = dir_for("unchecked")
      FileUtils.mkdir_p(dir)
      name = self.class.name_for(task_id, time)
      meta = { "task" => task_id, "origin" => origin, "question" => question.to_s, "created_at" => time.iso8601,
               "sources" => Array(sources) }
      text = "#{YAML.dump(meta)}---\n#{markdown.to_s.strip}\n"
      tmp = File.join(dir, ".#{name}.#{Process.pid}.#{Thread.current.object_id}.tmp")
      File.write(tmp, text)
      File.rename(tmp, File.join(dir, name))
      name
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end

    # Every *.md right under the state directories, the latest added or
    # edited first: [{name, state, title, question, origin, task,
    # created_at, updated_at, openable}]
    def list
      STATES.flat_map do |state|
        dir = dir_for(state)
        next [] unless File.directory?(dir)
        Dir.children(dir).filter_map do |name|
          next if name.start_with?(".") || !name.end_with?(".md")
          path = File.join(dir, name)
          next if File.symlink?(path) || !File.file?(path)
          doc = parse(read_text(path))
          { "name" => name, "state" => state, "title" => title(doc, name), "question" => doc[:meta]["question"]&.to_s,
            "origin" => doc[:meta]["origin"]&.to_s, "task" => doc[:meta]["task"] || doc[:meta]["card"],
            "created_at" => created_at(doc[:meta], path), "updated_at" => File.mtime(path).iso8601,
            "openable" => NAME.match?(name) }
        rescue SystemCallError
          nil
        end
      end.sort_by { [_1["updated_at"], _1["created_at"].to_s, _1["name"]] }.reverse
    end

    # One document: {name, state, title, meta, body} (body without the front
    # matter), or nil when the state or the name is not allowed or there is
    # no such file.
    def read(state, name)
      path = path_for(state, name) or return nil
      doc = parse(read_text(path))
      { "name" => name, "state" => state, "title" => title(doc, name),
        "meta" => doc[:meta].merge("created_at" => created_at(doc[:meta], path)), "body" => doc[:body] }
    rescue SystemCallError
      nil
    end

    # Where a document is now (it may have been moved since it was written):
    # its state, or nil when it is gone. Quarantine is looked at first: a
    # copy there means the name is not to be trusted.
    def locate(name)
      %w[quarantine unchecked checked].find { path_for(_1, name) }
    end

    # Moves a document to another state; returns false when it is not there.
    def move(name, to)
      raise ArgumentError, "unknown state #{to.inspect}" unless STATES.include?(to)
      from = locate(name) or return false
      return true if from == to
      FileUtils.mkdir_p(dir_for(to))
      File.rename(path_for(from, name), File.join(dir_for(to), name))
      true
    end

    def self.conclusion_of(body)
      lines = body.to_s.lines
      start = lines.index { _1.match?(/\A\#{1,6}\s*(?:Conclusion|結論)/) }
      # The Conclusion section (結論 in notes written in Japanese); without
      # one, what comes before the first section (the title left out).
      rest = if start
               lines[(start + 1)..]
             else
               lines.drop_while { _1.strip.empty? }.then { _1.first&.match?(/\A#\s/) ? _1.drop(1) : _1 }
             end
      stop = rest.index { _1.match?(/\A\#{1,6}\s/) } || rest.size
      text = rest[0, stop].join.strip
      # Nothing there either: the text of the whole document, headings left out.
      text = lines.reject { _1.match?(/\A\#{1,6}\s/) }.join.strip if text.empty? && !start
      text.length > CONCLUSION_CHARS ? "#{text[0, CONCLUSION_CHARS - 1]}…" : text
    end

    private

    # The file for an allowed state and name: right under the state's
    # directory, a regular file, not a symlink.
    def path_for(state, name)
      return nil unless STATES.include?(state)
      return nil unless name.is_a?(String) && name.valid_encoding? && NAME.match?(name)
      dir = dir_for(state)
      path = File.join(dir, name)
      return nil if File.symlink?(path) || !File.file?(path)
      return nil unless File.dirname(File.realpath(path)) == File.realpath(dir)
      path
    rescue SystemCallError
      nil
    end

    def read_text(path) = File.read(path, encoding: "UTF-8").scrub

    # {meta:, body:}. A broken or missing front matter is no front matter.
    def parse(text)
      text = text.delete_prefix("﻿")
      if (m = text.match(/\A---\r?\n(.*?)^---[ \t]*\r?\n?/m))
        meta = begin
          YAML.safe_load(m[1], permitted_classes: [Time, Date], aliases: false)
        rescue Psych::Exception
          nil
        end
        if meta.is_a?(Hash)
          meta = meta.to_h { |k, v| [k.to_s, v.is_a?(Time) || v.is_a?(Date) ? v.iso8601 : v] }
          return { meta: meta, body: m.post_match }
        end
      end
      { meta: {}, body: text }
    end

    def title(doc, name)
      heading = doc[:body][/^#[ \t]+(.+)$/, 1]&.strip
      heading = nil if heading&.empty?
      heading || doc[:meta]["title"]&.to_s || name.delete_suffix(".md")
    end

    def created_at(meta, path)
      value = meta["created_at"]
      return Time.iso8601(value.to_s).iso8601 if value
      File.mtime(path).iso8601
    rescue ArgumentError
      File.mtime(path).iso8601
    end
  end
end
