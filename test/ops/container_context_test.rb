require "test_helper"

class ContainerContextTest < ActiveSupport::TestCase
  # The image build also checks that Docker actually copies these files.
  test "the build allowlist covers shipped themes, illustrations and error pages" do
    rules = Rails.root.join(".dockerignore").read.lines.map(&:strip)
    assert_includes rules, "**"
    BoardExtension::SAMPLES.each_key do |slug|
      filename = BoardExtension.sample_filename(slug)
      rule = filename.end_with?(".zip") ? filename : "*.json"
      assert_includes rules, "!packages/#{rule}"
      assert_predicate Rails.root.join("packages", filename), :file?
    end
    %w[public/error-pages.css app/assets/images/*.svg app/assets/javascripts/*.js app/views/**/*.builder].each do |file|
      assert_includes rules, "!#{file}"
    end
    refute_includes rules, "!packages/*.zip"
    refute_includes rules, "!public/robots.txt"
  end
end
