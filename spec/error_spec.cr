require "./spec_helper"

private def api_error(status = 429, **headers)
  h = HTTP::Headers.new
  headers.each { |k, v| h[k.to_s.tr("_", "-")] = v }
  Agent::ApiError.new(status, "x", headers: h)
end

describe Agent::ApiError do
  it "survives absurd Retry-After values" do
    api_error(retry_after: "2592000").retry_after.should eq(30.days)
    api_error(retry_after: "1e300").retry_after.should be_nil
    api_error(retry_after: "Infinity").retry_after.should be_nil
    api_error(retry_after: "NaN").retry_after.should be_nil
    api_error(retry_after: "-5").retry_after.should be_nil
    api_error(retry_after: "9" * 400).retry_after.should eq(Agent::ApiError::MAX_RETRY_AFTER)
    api_error(retry_after: "Fri, 01 Jan 9999 00:00:00 GMT").retry_after.should eq(Agent::ApiError::MAX_RETRY_AFTER)
    api_error(retry_after_ms: "1e300").retry_after.should be_nil
  end
end

describe Agent::StreamError do
  it "takes retryability from a status-like or transient code" do
    Agent::StreamError.new("x", "502").retryable?.should be_true
    Agent::StreamError.new("x", "402").retryable?.should be_false
    Agent::StreamError.new("x", "overloaded_error").retryable?.should be_true
    Agent::StreamError.new("x", "invalid_request_error").retryable?.should be_false
    Agent::StreamError.new("x").retryable?.should be_false
    Agent::StreamError.new("x", retryable: true).retryable?.should be_true
  end
end
