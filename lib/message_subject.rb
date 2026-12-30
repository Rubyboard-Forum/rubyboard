# The private move format carries a plain, optional single-line subject.
# Keep this validator independent of Rails for the stand-alone native bridge.
module MessageSubject
  LIMIT = 255

  def self.valid?(value)
    value.nil? || (value.is_a?(String) && value.valid_encoding? && value.length <= LIMIT &&
      !value.match?(/[[:cntrl:]\u2028\u2029]/))
  end

  def self.present?(value)
    value.is_a?(String) && !value.strip.empty?
  end
end
