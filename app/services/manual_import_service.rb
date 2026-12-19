# frozen_string_literal: true

require "find"

# Imports a file or folder already in a download folder, chosen by an admin,
# through the same post-processing as a download Shelfarr started.
class ManualImportService
  class Error < StandardError; end

  Root = Data.define(:id, :path, :label, :download_client)
  Entry = Data.define(:name, :relative_path, :directory, :size_bytes, :modified_at,
    :book_type, :parsed_title, :parsed_author, :importable, :imported)
  Listing = Data.define(:root, :relative_path, :parent_relative_path, :entries, :truncated)

  MAX_LISTED_ENTRIES = 500
  TYPE_SCAN_LIMIT = 200
  # A request in one of these states has no download in flight, so a manual
  # import takes it over instead of creating a second request for the book.
  TAKEOVER_STATUSES = %w[pending searching not_found failed awaiting_purchase].freeze
  BUSY_STATUSES = %w[downloading processing].freeze
  METADATA_SOURCES = %w[hardcover google_books openlibrary comic_vine].freeze
  METADATA_FIELDS = %i[title author cover_url year description series series_position].freeze

  class << self
    def roots
      seen = {}
      root_candidates.filter_map do |id, path, label, client|
        canonical = canonical_directory(path)
        next unless RemoteResult.succeeded?(canonical) && canonical.present?
        next if seen[canonical]

        seen[canonical] = true
        Root.new(id: id, path: canonical, label: label, download_client: client)
      end
    end

    # Download roots a manual import may come from; post-processing refuses any
    # source outside them.
    def import_roots(download_client)
      [
        SettingsService.get(:download_local_path, default: "/downloads"),
        download_client&.download_path
      ].compact_blank
    end

    def find_root!(root_id)
      roots.find { |root| root.id == root_id.to_s } ||
        raise(Error, "That download folder is not configured.")
    end

    def list(root, relative_path = nil)
      directory = resolve!(root, relative_path, allow_root: true)
      raise Error, "That path is not a folder." unless File.directory?(directory)

      relative = relative_to(root, directory)
      paths = Dir.children(directory).reject { |name| name.start_with?(".") }
        .map { |name| File.join(directory, name) }
        .sort_by { |path| [ -modified_time(path), File.basename(path).downcase ] }
      truncated = paths.size > MAX_LISTED_ENTRIES
      paths = paths.first(MAX_LISTED_ENTRIES)
      shared = shared_roots(root)
      imported = imported_paths(paths)

      entries = paths.map { |path| build_entry(root, path, shared, imported) }.grep(Entry)

      parent = relative.present? ? relative_to(root, File.dirname(directory)) : nil
      Listing.new(root: root, relative_path: relative, parent_relative_path: parent,
        entries: entries, truncated: truncated)
    rescue SystemCallError => error
      raise Error, "Shelfarr cannot read that folder (#{error.class.name.demodulize})."
    end

    def entry(root, relative_path)
      path = resolve!(root, relative_path)
      entry = build_entry(root, path, shared_roots(root), imported_paths([ path ]))
      raise Error, "That path cannot be imported." unless entry.is_a?(Entry)

      entry
    rescue SystemCallError => error
      raise Error, "Shelfarr cannot read that path (#{error.class.name.demodulize})."
    end

    # Books an import may be matched to: same format, no library file or
    # reservation, and no download in flight.
    def available_books(book_type)
      Book.where(book_type: book_type)
        .where("file_path IS NULL OR TRIM(file_path) = ''")
        .where(acquisition_reservation_token: nil)
        .where.not(id: Request.where(status: BUSY_STATUSES).select(:book_id))
    end

    def open_request_book_ids(book_ids)
      Request.where(book_id: book_ids, status: TAKEOVER_STATUSES).distinct.pluck(:book_id).to_set
    end

    def content_kind_for(book_type)
      book_type.to_s == "comicbook" ? ContentKinds::GRAPHIC : ContentKinds::BOOK
    end

    # A release name's bracketed tags, such as "(LibriVox)" or "[64kbps]",
    # make a poor search query.
    def search_query_for(entry)
      entry.parsed_title.to_s.gsub(/[\(\[\{][^\)\]\}]*[\)\]\}]/, " ").squish
    end

    def import!(user:, root_id:, relative_path:, book_type:, book_id: nil, work_id: nil, metadata: {}, title: nil, author: nil)
      root = find_root!(root_id)
      path = resolve!(root, relative_path)
      if shared_roots(root).include?(path)
        raise Error, "Choose a download inside this folder, not a shared download folder."
      end
      raise Error, "Choose a format." unless Book.book_types.key?(book_type.to_s)

      download = nil
      ActiveRecord::Base.transaction do
        book = select_book!(book_id: book_id, work_id: work_id, metadata: metadata, title: title, author: author,
          book_type: book_type.to_s)
        request = take_over_request(book) ||
          user.requests.create!(book: book, status: :downloading, created_via: "manual_import")
        download = request.downloads.create!(
          name: File.basename(path),
          status: :completed,
          progress: 100,
          download_path: path,
          download_type: Download::MANUAL_IMPORT_TYPE,
          download_client: root.download_client,
          size_bytes: File.file?(path) ? File.size(path) : nil
        )
      end

      ActivityTracker.track("download.manually_imported", user: user, trackable: download.request,
        details: { download_id: download.id, book_id: download.request.book_id })
      PostProcessingJob.perform_later(download.id)
      download
    rescue ActiveRecord::RecordInvalid => error
      raise Error, error.record.errors.full_messages.to_sentence
    rescue SystemCallError => error
      raise Error, "Shelfarr cannot read that path (#{error.class.name.demodulize})."
    end

    private

    def root_candidates
      local = [ "local", SettingsService.get(:download_local_path, default: "/downloads"), "Download folder", nil ]
      clients = DownloadClient.enabled.by_priority.map do |client|
        [ "client-#{client.id}", client.download_path, client.name, client ]
      end
      [ *clients, local ].reject { |candidate| candidate[1].blank? }
    end

    def select_book!(book_id:, work_id:, metadata:, title:, author:, book_type:)
      if book_id.present?
        book = Book.lock.find(book_id)
      elsif work_id.present?
        book = book_for_work_id(work_id, book_type)
      else
        book = Book.new(title: title.to_s.strip, author: author.to_s.strip.presence, book_type: book_type,
          content_kind: content_kind_for(book_type))
      end

      raise Error, "Choose a book with the same format as this import." if book.book_type != book_type
      if book.persisted? && (book.acquisition_blocked? || book.requests.where(status: BUSY_STATUSES).exists?)
        raise Error, "This book already has a library file or a download in progress. Choose another book."
      end

      if work_id.present? && book_id.blank?
        fallback = metadata.to_h.symbolize_keys.slice(*METADATA_FIELDS).transform_values { |value| value.to_s.strip }
        raise Error, "That search result has no title." if book.new_record? && fallback[:title].blank?

        BookMetadataBackfillService.apply!(book, work_id: work_id, source_work_ids: [ work_id ],
          fallback_attrs: fallback.merge(content_kind: content_kind_for(book_type)), lookup_details: false, metadata: {})
      end
      book.save! if book.new_record?
      book
    rescue ActiveRecord::RecordNotFound
      raise Error, "That book is no longer available. Choose another book."
    end

    def book_for_work_id(work_id, book_type)
      source, source_id = Book.parse_work_id(work_id.to_s)
      raise Error, "Choose a search result." unless METADATA_SOURCES.include?(source) && source_id.present?

      book = Book.find_or_initialize_by_work_id(work_id.to_s, book_type: book_type)
      book.lock! if book.persisted?
      book
    end

    # The newest request for this book with nothing in flight becomes the
    # import's request, so whoever asked for the book sees it complete.
    def take_over_request(book)
      request = book.requests.where(status: TAKEOVER_STATUSES).order(created_at: :desc, id: :desc).lock.first
      return unless request

      request.update!(status: :downloading, attention_needed: false, issue_description: nil,
        next_retry_at: nil, completed_at: nil)
      request
    end

    def build_entry(root, path, shared, imported)
      stat = File.stat(path)
      directory = stat.directory?
      return unless directory || stat.file?

      book_type = directory ? directory_book_type(path) : file_book_type(path)
      return if !directory && book_type.nil?

      parsed = FilenameParserService.parse(directory ? "#{File.basename(path)}.dir" : File.basename(path))
      Entry.new(
        name: File.basename(path),
        relative_path: relative_to(root, path),
        directory: directory,
        size_bytes: directory ? nil : stat.size,
        modified_at: stat.mtime,
        book_type: book_type,
        parsed_title: parsed.title,
        parsed_author: parsed.author,
        importable: book_type.present? && !shared.include?(path),
        imported: imported.include?(path)
      )
    rescue SystemCallError => error
      RemoteResult::Failed.new(error)
    end

    def file_book_type(path)
      extension = File.extname(path).delete_prefix(".").downcase
      return :comicbook if Upload::COMICBOOK_EXTENSIONS.include?(extension)
      return :ebook if Upload::EBOOK_EXTENSIONS.include?(extension)

      :audiobook if Upload::AUDIOBOOK_EXTENSIONS.include?(extension)
    end

    # An audio file anywhere makes a folder an audiobook; archives alone do not.
    def directory_book_type(path)
      found = []
      scanned = 0
      Find.find(path) do |child|
        if File.basename(child).start_with?(".") && child != path
          Find.prune
          next
        end
        next unless File.file?(child)

        scanned += 1
        extension = File.extname(child).delete_prefix(".").downcase
        found << :audiobook if AudiobookBundleImportPlanner::KNOWN_AUDIO_EXTENSIONS.include?(extension)
        found << :comicbook if Upload::COMICBOOK_EXTENSIONS.include?(extension)
        found << :ebook if Upload::EBOOK_EXTENSIONS.include?(extension)
        break if found.include?(:audiobook) || scanned >= TYPE_SCAN_LIMIT
      end
      [ :audiobook, :comicbook, :ebook ].find { |type| found.include?(type) }
    end

    def resolve!(root, relative_path, allow_root: false)
      relative = relative_path.to_s
      raise Error, "That path is outside the download folder." if relative.start_with?("/") || relative.include?("\0")

      expanded = File.expand_path(relative, root.path)
      unless expanded == root.path || expanded.start_with?("#{root.path}#{File::SEPARATOR}")
        raise Error, "That path is outside the download folder."
      end

      canonical = File.realpath(expanded)
      inside = canonical.start_with?("#{root.path}#{File::SEPARATOR}")
      return canonical if inside || (allow_root && canonical == root.path)

      raise Error, "That path is outside the download folder."
    rescue Errno::ENOENT
      raise Error, "That path no longer exists."
    end

    def relative_to(root, path)
      return "" if path == root.path

      path.delete_prefix("#{root.path}#{File::SEPARATOR}")
    end

    def shared_roots(root)
      [ nil, *DownloadClient.enabled.to_a, root.download_client ].uniq
        .flat_map { |client| PostProcessingJob.shared_download_roots(client) }
        .map { |path| canonical_directory(path) }
        .select { |path| RemoteResult.succeeded?(path) && path.present? }
        .push(root.path)
        .uniq
    end

    def modified_time(path)
      File.lstat(path).mtime.to_f
    rescue SystemCallError
      0.0
    end

    def imported_paths(paths)
      Download.completed.where(download_path: paths).pluck(:download_path).to_set
    end

    def canonical_directory(path)
      expanded = File.expand_path(path.to_s)
      return unless File.directory?(expanded)

      canonical = File.realpath(expanded)
      Pathname(canonical).root? ? nil : canonical
    rescue SystemCallError, ArgumentError => error
      RemoteResult::Failed.new(error)
    end
  end
end
