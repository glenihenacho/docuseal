# frozen_string_literal: true

require 'rails_helper'

describe Mcp::Tools::SendDocuments do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:ability) { Ability.new(author) }

  def result_json(result)
    JSON.parse(result[:content].first[:text])
  end

  describe '.call' do
    context 'with an existing template_id' do
      let(:template) do
        create(:template, account:, author:, only_field_types: %w[text date signature])
      end

      it 'creates a submission and returns a signing link and living document link' do
        result = described_class.call(
          { 'template_id' => template.id,
            'submitters' => [{ 'email' => 'john@example.com', 'name' => 'John' }] },
          author, ability
        )

        expect(result[:isError]).to be_nil

        json = result_json(result)

        expect(json['status']).to eq('pending')
        expect(json['document_url']).to include('/e/')
        expect(json['submitters'].first['signing_url']).to include('/s/')
        expect(json['submitters'].first['email']).to eq('john@example.com')
      end

      it 'defaults un-prefilled date fields to the current date placeholder' do
        result = described_class.call(
          { 'template_id' => template.id,
            'submitters' => [{ 'email' => 'john@example.com' }] },
          author, ability
        )

        expect(result[:isError]).to be_nil

        submission = Submission.find(result_json(result)['id'])
        date_field = submission.template_fields.find { |f| f['type'] == 'date' }

        expect(date_field['default_value']).to eq('{{date}}')
      end

      it 'does not override a date field that was explicitly prefilled' do
        result = described_class.call(
          { 'template_id' => template.id,
            'submitters' => [{ 'email' => 'john@example.com',
                               'fields' => [{ 'name' => 'Birthday', 'value' => '2000-01-01' }] }] },
          author, ability
        )

        submission = Submission.find(result_json(result)['id'])
        date_field = submission.template_fields.find { |f| f['type'] == 'date' }

        expect(date_field['default_value']).to eq('2000-01-01')
        expect(date_field['readonly']).to be(true)
      end
    end

    context 'when the template has no fields' do
      let(:template) { create(:template, account:, author:, only_field_types: []) }

      it 'returns an error' do
        result = described_class.call(
          { 'template_id' => template.id,
            'submitters' => [{ 'email' => 'john@example.com' }] },
          author, ability
        )

        expect(result[:isError]).to be(true)
        expect(result[:content].first[:text]).to eq('Template has no fields')
      end
    end

    context 'when no document or template is provided' do
      it 'returns an error' do
        result = described_class.call({ 'submitters' => [] }, author, ability)

        expect(result[:isError]).to be(true)
        expect(result[:content].first[:text]).to include('template_id')
      end
    end

    context 'with a document_base64' do
      let(:file_base64) do
        Base64.encode64(Rails.root.join('spec/fixtures/sample-document.pdf').read)
      end

      it 'builds a template from the uploaded document' do
        # The sample fixture has no form fields, so no submission is created;
        # this asserts the document upload + template-build path specifically.
        expect do
          described_class.call(
            { 'document_base64' => file_base64,
              'filename' => 'sample-document.pdf',
              'name' => 'Uploaded Agreement',
              'submitters' => [{ 'email' => 'john@example.com' }] },
            author, ability
          )
        end.to change(Template, :count).by(1)

        expect(Template.last.source).to eq('mcp')
        expect(Template.last.name).to eq('Uploaded Agreement')
      end
    end
  end
end
