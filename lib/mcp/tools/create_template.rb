# frozen_string_literal: true

module Mcp
  module Tools
    module CreateTemplate
      SCHEMA = {
        name: 'create_template',
        title: 'Create Template',
        description: 'Create a document template. Provide a URL to upload a PDF/DOCX file, or provide only a name ' \
                     'to create an empty template and receive an edit URL where the file can be uploaded via the UI.',
        inputSchema: {
          type: 'object',
          properties: {
            name: {
              type: 'string',
              description: 'Template name (used as the template name and required when url is not provided)'
            },
            url: {
              type: 'string',
              description: 'Optional URL of a PDF or DOCX file to upload. If omitted, an empty template is ' \
                           'created and the returned edit_url can be used to upload a file via the UI.'
            }
          },
          required: %w[name]
        },
        annotations: {
          readOnlyHint: false,
          destructiveHint: false,
          idempotentHint: false,
          openWorldHint: true
        }
      }.freeze

      module_function

      def call(arguments, current_user, current_ability)
        current_ability.authorize!(:create, Template.new(account_id: current_user.account_id, author: current_user))

        template =
          if arguments['url'].present?
            Mcp::BuildTemplate.call(user: current_user, name: arguments['name'], url: arguments['url'])
          else
            account = current_user.account

            Template.create!(
              account:,
              author: current_user,
              folder: account.default_template_folder,
              source: :mcp,
              name: arguments['name'].to_s.presence || 'New Template',
              fields: [],
              schema: []
            ).tap do |t|
              WebhookUrls.enqueue_events(t, 'template.created')
              SearchEntries.enqueue_reindex(t)
            end
          end

        {
          content: [
            {
              type: 'text',
              text: {
                id: template.id,
                name: template.name,
                edit_url: Rails.application.routes.url_helpers.edit_template_url(template,
                                                                                 **Docuseal.default_url_options)
              }.to_json
            }
          ]
        }
      end
    end
  end
end
