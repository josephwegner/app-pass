require "test_helper"
require "timeout"

class AdvisoryLockTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "an occupied pair is serialized across two database connections" do
    service = Object.new.extend(AppPass::Lifecycle)
    owner_entered = Queue.new
    release_owner = Queue.new
    owner = Thread.new do
      service.send(:with_pair, 42, 17) do
        owner_entered << true
        release_owner.pop
      end
    end

    Timeout.timeout(5) { owner_entered.pop }
    assert_nil service.send(:with_pair, 42, 17, wait: false) { flunk "concurrent operation acquired the occupied lock" }
    assert_equal :entered, service.send(:with_pair, 42, 18, wait: false) { :entered }

    release_owner << true
    owner.value
    assert_equal :entered, service.send(:with_pair, 42, 17, wait: false) { :entered }
  ensure
    release_owner << true if owner&.alive?
    owner&.join
  end
end
