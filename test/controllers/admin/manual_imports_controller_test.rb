# frozen_string_literal: true

require "test_helper"

class Admin::ManualImportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @download_base = File.realpath(Dir.mktmpdir("manual-import-controller"))
    SettingsService.set(:download_local_path, @download_base)
    FileUtils.mkdir_p(File.join(@download_base, "Jane Doe - The Long Road"))
    File.write(File.join(@download_base, "Jane Doe - The Long Road", "part 1.mp3"), "audio")
    sign_in_as(users(:two))
  end

  teardown do
    FileUtils.rm_rf(@download_base)
  end

  test "index lists the download folder" do
    get admin_manual_imports_path

    assert_response :success
    assert_select "li", text: /Jane Doe - The Long Road/
    assert_select "a[aria-label=?]", "Import Jane Doe - The Long Road"
  end

  test "new suggests a book from the entry name" do
    MetadataService.stub(:search, []) do
      get new_admin_manual_import_path(root: "local", path: "Jane Doe - The Long Road")
    end

    assert_response :success
    assert_select "input[name='q'][value=?]", "The Long Road"
    assert_select "input[name='manual_book[title]'][value=?]", "The Long Road"
    assert_select "input[name='manual_book[author]'][value=?]", "Jane Doe"
  end

  test "new lists metadata search results with an import button" do
    result = MetadataService::SearchResult.new(source: "openlibrary", source_id: "OL123W", title: "The Long Road",
      author: "Jane Doe", description: nil, year: 2001, cover_url: nil, has_audiobook: true, has_ebook: true,
      series_name: nil, series_position: nil)
    searched = nil
    search = ->(query, **options) { searched = [ query, options ]; [ result ] }
    MetadataService.stub(:search, search) do
      get new_admin_manual_import_path(root: "local", path: "Jane Doe - The Long Road")
    end

    assert_response :success
    assert_equal "The Long Road", searched.first
    assert_equal "book", searched.last[:content_kind]
    assert_select "form input[name='work_id'][value=?]", "openlibrary:OL123W"
    assert_select "button[aria-label=?]", "Import as The Long Road"
  end

  test "new still offers other choices when the metadata search fails" do
    MetadataService.stub(:search, ->(*) { raise MetadataService::Error, "down" }) do
      get new_admin_manual_import_path(root: "local", path: "Jane Doe - The Long Road")
    end

    assert_response :success
    assert_match "Book search failed", response.body
    assert_select "input[name='manual_book[title]']"
  end

  test "new shows books with an open request and hides ones downloading" do
    open_book = Book.create!(title: "The Long Road", author: "Jane Doe", book_type: :audiobook)
    Request.create!(book: open_book, user: users(:one), status: :not_found)
    busy_book = Book.create!(title: "The Long Road Busy", book_type: :audiobook)
    Request.create!(book: busy_book, user: users(:one), status: :downloading)

    MetadataService.stub(:search, []) do
      get new_admin_manual_import_path(root: "local", path: "Jane Doe - The Long Road")
    end

    assert_select "button[aria-label=?]", "Import as #{open_book.display_name}"
    assert_select "span", text: "Open request"
    assert_select "button[aria-label=?]", "Import as #{busy_book.display_name}", count: 0
  end

  test "create imports as a metadata search result" do
    post admin_manual_imports_path, params: {
      root: "local", path: "Jane Doe - The Long Road", book_type: "audiobook",
      work_id: "openlibrary:OL123W", metadata: { title: "The Long Road", author: "Jane Doe" }
    }

    request = Request.order(:id).last
    assert_redirected_to request_path(request)
    assert_equal "OL123W", request.book.open_library_work_id
  end

  test "create queues the import and opens the request" do
    assert_difference -> { Request.count }, 1 do
      post admin_manual_imports_path, params: {
        root: "local", path: "Jane Doe - The Long Road", book_type: "audiobook",
        manual_book: { title: "The Long Road", author: "Jane Doe" }
      }
    end

    request = Request.order(:id).last
    assert_redirected_to request_path(request)
    assert request.downloads.last.manual_import?
  end

  test "create returns to the match page with the reason when the path escapes the folder" do
    post admin_manual_imports_path, params: {
      root: "local", path: "../etc", book_type: "audiobook", manual_book: { title: "Escape" }
    }

    assert_redirected_to new_admin_manual_import_path(root: "local", path: "../etc", book_type: "audiobook")
    assert_equal "That path is outside the download folder.", flash[:alert]
  end

  test "non-admins cannot use manual import" do
    sign_in_as(users(:one))

    get admin_manual_imports_path

    assert_response :redirect
  end
end
