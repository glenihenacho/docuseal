# frozen_string_literal: true

module Mcp
  module BuildTemplate
    module_function

    # Builds and saves a Template from a remote URL or base64-encoded file.
    # Returns the persisted Template with its fields extracted from the document.
    #
    # rubocop:disable Metrics/MethodLength
    def call(user:, name: nil, url: nil, base64: nil, filename: nil)
      account = user.account

      template = Template.new(
        account:,
        author: user,
        folder: account.default_template_folder,
        source: :mcp,
        name: name.to_s.presence || 'New Template',
        fields: [],
        schema: []
      )

      file, resolved_filename = build_uploaded_file(url:, base64:, filename:)

      template.name = name.presence || File.basename(resolved_filename, '.*')
      template.save!

      documents, = Templates::CreateAttachments.call(template, { files: [file] }, extract_fields: true)
      schema = documents.map { |doc| { attachment_uuid: doc.uuid, name: doc.filename.base } }

      if template.fields.blank?
        template.fields = Templates::ProcessDocument.normalize_attachment_fields(template, documents)
      end

      template.update!(schema:)

      WebhookUrls.enqueue_events(template, 'template.created')
      SearchEntries.enqueue_reindex(template)

      template
    end
    # rubocop:enable Metrics/MethodLength

    def build_uploaded_file(url:, base64:, filename:)
      tempfile = Tempfile.new
      tempfile.binmode

      resolved_filename =
        if url.present?
          tempfile.write(DownloadUtils.call(url, validate: true).body)
          filename.presence || File.basename(URI.decode_www_form_component(URI.parse(url).path))
        else
          tempfile.write(Base64.decode64(base64.to_s))
          filename.presence || 'document.pdf'
        end

      tempfile.rewind

      file = ActionDispatch::Http::UploadedFile.new(
        tempfile:,
        filename: resolved_filename,
        type: Marcel::MimeType.for(tempfile)
      )

      [file, resolved_filename]
    end
  end
end
