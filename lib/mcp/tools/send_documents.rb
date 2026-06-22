# frozen_string_literal: true

module Mcp
  module Tools
    module SendDocuments
      SCHEMA = {
        name: 'send_documents',
        title: 'Send Documents',
        description: 'Send a document for signing and receive a ready-to-use signing link per signer. ' \
                     'Provide an existing template_id, or a document_url or document_base64 to upload a ' \
                     'PDF/DOCX on the fly. Fields can be prefilled by an agent (they become readonly) or ' \
                     'left blank for a human to complete via the returned link. Date fields default to the ' \
                     'current date unless a value is provided. The returned document_url is a living document ' \
                     'that updates as each party signs; all parties are notified once everyone has completed.',
        inputSchema: {
          type: 'object',
          properties: {
            template_id: {
              type: 'integer',
              description: 'Template identifier. Provide this, or document_url, or document_base64.'
            },
            document_url: {
              type: 'string',
              description: 'URL of a PDF or DOCX file to upload and use as the document.'
            },
            document_base64: {
              type: 'string',
              description: 'Base64-encoded PDF or DOCX file bytes to upload and use as the document.'
            },
            filename: {
              type: 'string',
              description: 'File name for the uploaded document (used with document_base64), e.g. agreement.pdf'
            },
            name: {
              type: 'string',
              description: 'Name for the document/submission when uploading via document_url or document_base64.'
            },
            submitters: {
              type: 'array',
              description: 'The list of submitters (signers)',
              items: {
                type: 'object',
                properties: {
                  email: {
                    type: 'string',
                    description: 'Submitter email address'
                  },
                  name: {
                    type: 'string',
                    description: 'Submitter name'
                  },
                  phone: {
                    type: 'string',
                    description: 'Submitter phone number in E.164 format'
                  },
                  role: {
                    type: 'string',
                    description: 'Signing role name from the template'
                  },
                  fields: {
                    type: 'array',
                    description: 'Prefill field values for this submitter (fields become readonly)',
                    items: {
                      type: 'object',
                      properties: {
                        name: {
                          type: 'string',
                          description: 'Field name'
                        },
                        value: {
                          description: 'Prefilled value for the field'
                        }
                      },
                      required: %w[name value]
                    }
                  }
                }
              }
            }
          },
          required: %w[submitters]
        },
        annotations: {
          readOnlyHint: false,
          destructiveHint: true,
          idempotentHint: false,
          openWorldHint: true
        }
      }.freeze

      module_function

      def call(arguments, current_user, current_ability)
        template = resolve_template(arguments, current_user, current_ability)

        return template if template.is_a?(Hash)

        if template.archived_at?
          return { content: [{ type: 'text', text: 'Template has been archived' }], isError: true }
        end

        current_ability.authorize!(:create, Submission.new(template:, account_id: current_user.account_id))

        return { content: [{ type: 'text', text: 'Template has no fields' }], isError: true } if template.fields.blank?

        submitters = build_submitters(arguments['submitters'], template)

        submissions = Submissions.create_from_submitters(
          template:,
          user: current_user,
          source: :mcp,
          submitters_order: 'random',
          submissions_attrs: { submitters: submitters },
          params: { 'send_email' => true, 'send_completed_email' => true, 'submitters' => submitters }
        )

        if submissions.blank?
          return { content: [{ type: 'text', text: 'No valid submitters provided' }], isError: true }
        end

        deliver_and_reindex(submissions)

        { content: [{ type: 'text', text: build_result(submissions.first).to_json }] }
      rescue Submissions::CreateFromSubmitters::BaseError => e
        { content: [{ type: 'text', text: e.message }], isError: true }
      end

      # Sends signature requests, fires the submission.created webhook, processes any
      # already-completed (prefilled) submitters, and reindexes for search.
      def deliver_and_reindex(submissions)
        WebhookUrls.enqueue_events(submissions, 'submission.created')

        Submissions.send_signature_requests(submissions)

        submissions.each do |submission|
          submission.submitters.each do |submitter|
            next unless submitter.completed_at?

            ProcessSubmitterCompletionJob.perform_async('submitter_id' => submitter.id,
                                                        'send_invitation_email' => false)
          end
        end

        SearchEntries.enqueue_reindex(submissions)
      end

      def resolve_template(arguments, current_user, current_ability)
        if arguments['template_id'].present?
          template = Template.accessible_by(current_ability).find_by(id: arguments['template_id'])

          return { content: [{ type: 'text', text: 'Template not found' }], isError: true } unless template

          return template
        end

        if arguments['document_url'].present? || arguments['document_base64'].present?
          current_ability.authorize!(:create,
                                     Template.new(account_id: current_user.account_id, author: current_user))

          begin
            return Mcp::BuildTemplate.call(
              user: current_user,
              name: arguments['name'],
              url: arguments['document_url'],
              base64: arguments['document_base64'],
              filename: arguments['filename']
            )
          rescue StandardError => e
            return { content: [{ type: 'text', text: "Failed to process document: #{e.message}" }], isError: true }
          end
        end

        { content: [{ type: 'text', text: 'Provide a template_id, document_url, or document_base64' }],
          isError: true }
      end

      # Builds the submitter attrs, prefilling agent-provided values (readonly) and
      # defaulting any un-prefilled date field to the current date ({{date}}).
      def build_submitters(raw_submitters, template)
        date_fields_by_role = date_field_names_by_role(template)

        single_role = template.submitters.size == 1 ? template.submitters.first['name'] : nil

        Array.wrap(raw_submitters).map do |s|
          attrs = s.slice('email', 'name', 'role', 'phone').compact_blank

          provided = Array.wrap(s['fields']).filter_map do |f|
            next if f['name'].blank?

            { 'name' => f['name'], 'default_value' => f['value'], 'readonly' => true }
          end

          provided_names = provided.map { |f| f['name'].to_s.downcase }

          role = (attrs['role'].presence || single_role).to_s.downcase

          date_defaults = date_fields_by_role[role].to_a.filter_map do |field_name|
            next if provided_names.include?(field_name.to_s.downcase)

            { 'name' => field_name, 'default_value' => '{{date}}', 'readonly' => false }
          end

          fields = provided + date_defaults
          attrs['fields'] = fields if fields.present?

          attrs.with_indifferent_access
        end
      end

      # Maps signing role name => [date field names] for the template.
      def date_field_names_by_role(template)
        submitters_index = template.submitters.index_by { |sub| sub['uuid'] }

        template.fields.each_with_object(Hash.new { |h, k| h[k] = [] }) do |field, acc|
          next unless field['type'] == 'date'
          next if field['name'].blank?

          role = submitters_index[field['submitter_uuid']]&.dig('name')

          acc[role.to_s.downcase] << field['name']
        end
      end

      def build_result(submission)
        url_helpers = Rails.application.routes.url_helpers

        {
          id: submission.id,
          status: 'pending',
          document_url: url_helpers.submissions_preview_url(submission.slug, **Docuseal.default_url_options),
          submitters: submission.submitters.map do |submitter|
            {
              email: submitter.email,
              name: submitter.name,
              role: role_name(submission, submitter),
              status: submitter.status,
              signing_url: url_helpers.submit_form_url(slug: submitter.slug, **Docuseal.default_url_options)
            }.compact
          end
        }
      end

      def role_name(submission, submitter)
        (submission.template_submitters || submission.template.submitters)
          .find { |e| e['uuid'] == submitter.uuid }&.dig('name')
      end
    end
  end
end
