# frozen_string_literal: true

module Admin
  class ManualImportsController < BaseController
    MATCH_PAGE_SIZE = 20
    METADATA_RESULT_LIMIT = 10

    def index
      @import_mode = SettingsService.get(:completed_download_import_mode, default: "copy")
      @roots = ManualImportService.roots
      @root = params[:root].present? ? @roots.find { |root| root.id == params[:root] } : @roots.first
      return if @root.nil?

      @listing = ManualImportService.list(@root, params[:path])
    rescue ManualImportService::Error => error
      flash.now[:alert] = error.message
      @listing = nil
    end

    def new
      @import_mode = SettingsService.get(:completed_download_import_mode, default: "copy")
      @root = ManualImportService.find_root!(params[:root])
      @entry = ManualImportService.entry(@root, params[:path])
      unless @entry.importable
        redirect_to admin_manual_imports_path(root: @root.id), alert: "That path cannot be imported."
        return
      end

      parent = File.dirname(@entry.relative_path)
      @parent_path = parent == "." ? nil : parent
      prepare_match
    rescue ManualImportService::Error => error
      redirect_to admin_manual_imports_path(root: params[:root]), alert: error.message
    end

    def create
      download = ManualImportService.import!(
        user: Current.user,
        root_id: params[:root],
        relative_path: params[:path],
        book_type: params[:book_type],
        **book_selection
      )
      redirect_to request_path(download.request), notice: "Import queued for #{download.request.book.display_name}."
    rescue ManualImportService::Error => error
      redirect_to new_admin_manual_import_path(root: params[:root], path: params[:path], book_type: params[:book_type]),
        alert: error.message
    end

    private

    def prepare_match
      @book_type = Book.book_types.key?(params[:book_type].to_s) ? params[:book_type].to_s : @entry.book_type.to_s
      @match_query = params.fetch(:q, ManualImportService.search_query_for(@entry)).to_s.strip.first(200)
      @match_page = Integer(params[:page], exception: false).to_i.clamp(1, 100_000)
      @manual_book = Book.new(title: ManualImportService.search_query_for(@entry).presence || @entry.parsed_title,
        author: @entry.parsed_author)
      @metadata_results = metadata_results

      books = ManualImportService.available_books(@book_type)
      if @match_query.present?
        query = "%#{Book.sanitize_sql_like(@match_query)}%"
        books = books.where("title LIKE :query ESCAPE '\\' OR author LIKE :query ESCAPE '\\'", query: query)
      end
      @match_books = books.order(:title, :id)
        .offset((@match_page - 1) * MATCH_PAGE_SIZE)
        .limit(MATCH_PAGE_SIZE + 1)
        .to_a
      @open_request_book_ids = ManualImportService.open_request_book_ids(@match_books.map(&:id))
    end

    def metadata_results
      return [] if @match_query.blank?

      MetadataService.search(@match_query, limit: METADATA_RESULT_LIMIT,
        content_kind: ManualImportService.content_kind_for(@book_type)).first(METADATA_RESULT_LIMIT)
    rescue HardcoverClient::Error, GoogleBooksClient::Error, OpenLibraryClient::Error, ComicVineClient::Error,
      MetadataService::Error => error
      Rails.logger.warn("[ManualImport] Metadata search failed: #{error.message}")
      RemoteResult::Failed.new(error)
    end

    def book_selection
      if params[:book_id].present?
        { book_id: params[:book_id] }
      elsif params[:work_id].present?
        { work_id: params[:work_id],
          metadata: params.fetch(:metadata, {}).permit(*ManualImportService::METADATA_FIELDS).to_h }
      else
        fields = params.fetch(:manual_book, {}).permit(:title, :author)
        { title: fields[:title], author: fields[:author] }
      end
    end
  end
end
