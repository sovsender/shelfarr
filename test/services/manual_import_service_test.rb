# frozen_string_literal: true

require "test_helper"

class ManualImportServiceTest < ActiveJob::TestCase
  setup do
    @download_base = File.realpath(Dir.mktmpdir("manual-import-downloads"))
    @output_base = Dir.mktmpdir("manual-import-output")
    SettingsService.set(:download_local_path, @download_base)
    SettingsService.set(:audiobook_output_path, @output_base)
    SettingsService.set(:ebook_output_path, @output_base)
    SettingsService.set(:completed_download_import_mode, "copy")

    @release = File.join(@download_base, "Jane Doe - The Long Road")
    FileUtils.mkdir_p(@release)
    File.write(File.join(@release, "part 1.mp3"), "audio")
    File.write(File.join(@download_base, "Some Author - Ebook Title.epub"), "epub")
    FileUtils.mkdir_p(File.join(@download_base, "notes"))
    File.write(File.join(@download_base, "notes", "readme.txt"), "text")
    File.write(File.join(@download_base, "random.nfo"), "nfo")
    @root = ManualImportService.find_root!("local")
  end

  teardown do
    FileUtils.rm_rf(@download_base)
    FileUtils.rm_rf(@output_base)
  end

  test "lists folders and supported book files with their inferred format" do
    entries = ManualImportService.list(@root).entries.index_by(&:name)

    assert_equal :audiobook, entries.fetch("Jane Doe - The Long Road").book_type
    assert entries.fetch("Jane Doe - The Long Road").importable
    assert_equal :ebook, entries.fetch("Some Author - Ebook Title.epub").book_type
    assert_nil entries.fetch("notes").book_type
    assert_not entries.fetch("notes").importable
    assert_not entries.key?("random.nfo")
  end

  test "parses the author and title from the entry name" do
    entry = ManualImportService.entry(@root, "Jane Doe - The Long Road")

    assert_equal "The Long Road", entry.parsed_title
    assert_equal "Jane Doe", entry.parsed_author
  end

  test "refuses paths outside the download folder" do
    outside = Dir.mktmpdir("manual-import-outside")
    File.symlink(outside, File.join(@download_base, "escape"))

    assert_raises(ManualImportService::Error) { ManualImportService.list(@root, "..") }
    assert_raises(ManualImportService::Error) { ManualImportService.list(@root, "escape") }
    assert_raises(ManualImportService::Error) { ManualImportService.entry(@root, "/etc") }
  ensure
    FileUtils.rm_rf(outside) if outside
  end

  test "refuses to import a shared download folder" do
    client = create_client
    FileUtils.mkdir_p(File.join(@download_base, "books"))
    root = ManualImportService.roots.find { |candidate| candidate.path == @download_base }
    assert_equal client, root.download_client

    assert_not ManualImportService.list(root).entries.find { |entry| entry.name == "books" }.importable
    assert_raises(ManualImportService::Error) do
      ManualImportService.import!(user: users(:two), root_id: root.id, relative_path: "books",
        book_type: "audiobook", title: "Books")
    end
  ensure
    client&.destroy
  end

  test "import creates a request and a completed manual download, then post-processes it" do
    download = nil
    assert_enqueued_with(job: PostProcessingJob) do
      download = ManualImportService.import!(user: users(:two), root_id: "local",
        relative_path: "Jane Doe - The Long Road", book_type: "audiobook",
        title: "The Long Road", author: "Jane Doe")
    end

    assert download.completed?
    assert download.manual_import?
    assert_equal @release, download.download_path
    assert download.request.downloading?
    assert_equal "manual_import", download.request.created_via

    LibraryPlatformClient.stub(:configured?, false) do
      perform_enqueued_jobs
    end

    assert download.request.reload.completed?
    assert File.exist?(File.join(@output_base, "Jane Doe", "The Long Road", "part 1.mp3"))
    assert File.exist?(File.join(@release, "part 1.mp3")), "the download keeps its files"
    assert ManualImportService.list(@root).entries.find { |entry| entry.name == "Jane Doe - The Long Road" }.imported
  end

  test "hardlink import links the library file to the downloaded file" do
    SettingsService.set(:completed_download_import_mode, "hardlink")
    download = ManualImportService.import!(user: users(:two), root_id: "local",
      relative_path: "Jane Doe - The Long Road", book_type: "audiobook",
      title: "The Long Road", author: "Jane Doe")

    LibraryPlatformClient.stub(:configured?, false) do
      perform_enqueued_jobs
    end

    assert download.request.reload.completed?
    imported = File.join(@output_base, "Jane Doe", "The Long Road", "part 1.mp3")
    source = File.join(@release, "part 1.mp3")
    assert_equal File.stat(source).ino, File.stat(imported).ino
  end

  test "imports into an existing book of the same format" do
    book = Book.create!(title: "The Long Road", author: "Jane Doe", book_type: :audiobook)

    download = ManualImportService.import!(user: users(:two), root_id: "local",
      relative_path: "Jane Doe - The Long Road", book_type: "audiobook", book_id: book.id)

    assert_equal book, download.request.book
  end

  test "refuses a book with a different format or a download in flight" do
    ebook = Book.create!(title: "The Long Road", book_type: :ebook)
    assert_raises(ManualImportService::Error) do
      ManualImportService.import!(user: users(:two), root_id: "local",
        relative_path: "Jane Doe - The Long Road", book_type: "audiobook", book_id: ebook.id)
    end

    downloading = Book.create!(title: "Downloading", book_type: :audiobook)
    Request.create!(book: downloading, user: users(:one), status: :downloading)
    assert_no_difference -> { Request.count } do
      error = assert_raises(ManualImportService::Error) do
        ManualImportService.import!(user: users(:two), root_id: "local",
          relative_path: "Jane Doe - The Long Road", book_type: "audiobook", book_id: downloading.id)
      end
      assert_match "download in progress", error.message
    end
  end

  test "takes over an open request for the book instead of creating another" do
    book = Book.create!(title: "The Long Road", author: "Jane Doe", book_type: :audiobook)
    open_request = Request.create!(book: book, user: users(:one), status: :searching,
      attention_needed: true, issue_description: "No results")

    download = nil
    assert_no_difference -> { Request.count } do
      download = ManualImportService.import!(user: users(:two), root_id: "local",
        relative_path: "Jane Doe - The Long Road", book_type: "audiobook", book_id: book.id)
    end

    assert_equal open_request, download.request
    open_request.reload
    assert open_request.downloading?
    assert_not open_request.attention_needed
    assert_equal users(:one), open_request.user, "the requester keeps the request"

    LibraryPlatformClient.stub(:configured?, false) do
      perform_enqueued_jobs
    end
    assert open_request.reload.completed?
  end

  test "imports as a metadata search result, creating the book from it" do
    download = ManualImportService.import!(user: users(:two), root_id: "local",
      relative_path: "Jane Doe - The Long Road", book_type: "audiobook",
      work_id: "openlibrary:OL123W",
      metadata: { title: "The Long Road", author: "Jane Doe", year: "2001", series: "Roads", series_position: "1" })

    book = download.request.book
    assert_equal "OL123W", book.open_library_work_id
    assert_equal "The Long Road", book.title
    assert_equal "Jane Doe", book.author
    assert_equal 2001, book.year
    assert_equal "Roads", book.series
    assert book.audiobook?
  end

  test "a metadata result reuses the book Shelfarr already has for that work" do
    existing = Book.create!(title: "The Long Road", author: "Jane Doe", book_type: :audiobook,
      open_library_work_id: "OL123W")

    assert_no_difference -> { Book.count } do
      download = ManualImportService.import!(user: users(:two), root_id: "local",
        relative_path: "Jane Doe - The Long Road", book_type: "audiobook",
        work_id: "openlibrary:OL123W", metadata: { title: "Another Title" })
      assert_equal existing, download.request.book
      assert_equal "The Long Road", existing.reload.title, "metadata only fills blanks"
    end
  end

  test "refuses a metadata result from an unknown source or without a title" do
    assert_raises(ManualImportService::Error) do
      ManualImportService.import!(user: users(:two), root_id: "local",
        relative_path: "Jane Doe - The Long Road", book_type: "audiobook",
        work_id: "elsewhere:1", metadata: { title: "X" })
    end
    assert_raises(ManualImportService::Error) do
      ManualImportService.import!(user: users(:two), root_id: "local",
        relative_path: "Jane Doe - The Long Road", book_type: "audiobook",
        work_id: "openlibrary:OL9W", metadata: { title: " " })
    end
  end

  test "search query drops bracketed release tags" do
    entry = ManualImportService.list(@root).entries.first
    assert_equal "Caedmons Hymn", ManualImportService.search_query_for(entry.with(parsed_title: "Caedmons Hymn (librivox) [64kbps]"))
  end

  test "manual downloads resolve to the chosen path, not a same-named entry elsewhere" do
    client = create_client
    nested = File.join(@download_base, "older", "Jane Doe - The Long Road")
    FileUtils.mkdir_p(nested)
    File.write(File.join(nested, "other.mp3"), "audio")
    FileUtils.mkdir_p(File.join(@download_base, "books", "Jane Doe - The Long Road"))
    File.write(File.join(@download_base, "books", "Jane Doe - The Long Road", "decoy.mp3"), "audio")

    download = ManualImportService.import!(user: users(:two), root_id: "client-#{client.id}",
      relative_path: "older/Jane Doe - The Long Road", book_type: "audiobook", title: "The Long Road", author: "Jane Doe")
    assert_equal client, download.download_client

    LibraryPlatformClient.stub(:configured?, false) do
      perform_enqueued_jobs
    end

    destination = File.join(@output_base, "Jane Doe", "The Long Road")
    assert File.exist?(File.join(destination, "other.mp3"))
    assert_not File.exist?(File.join(destination, "decoy.mp3"))
  ensure
    client&.destroy
  end

  private

  def create_client
    DownloadClient.create!(name: "Manual Import qBittorrent", client_type: "qbittorrent", url: "http://localhost:8080",
      username: "admin", category: "books", download_path: @download_base, priority: 0, enabled: true,
      torrent_verification_max_attempts: 10, torrent_verification_wait_time: 2)
  end
end
