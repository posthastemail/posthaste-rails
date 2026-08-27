# frozen_string_literal: true

require 'test_helper'
require 'active_job'
require 'logger'

# `deliver_later` is the way most production Rails apps actually send, so
# "every deliver_later stays as it is" is a claim that has to be run rather
# than asserted.
#
# It works for the same reason everything else does: `deliver_later` enqueues
# ActionMailer's own delivery job, which eventually calls `deliver_now`, which
# calls this delivery method. Nothing here is aware of ActiveJob at all — which
# is the point, and is exactly what a hand-rolled sender would have broken.
class DeliverLaterTest < Minitest::Test
  include Posthaste::TestSupport

  def setup
    @job_logger = ActiveJob::Base.logger
    @mailer_logger = ActionMailer::Base.logger
    ActiveJob::Base.logger = Logger.new(IO::NULL)
    ActionMailer::Base.logger = Logger.new(IO::NULL)
    # `:inline` performs the job in this process, which is what makes the
    # assertion about the transport meaningful.
    ActiveJob::Base.queue_adapter = :inline

    @transport = Posthaste::TestSupport.install(
      StubTransport.new(Posthaste::TestSupport.accepted, Posthaste::TestSupport.accepted)
    )
  end

  def teardown
    ActiveJob::Base.logger = @job_logger
    ActionMailer::Base.logger = @mailer_logger
  end

  def test_deliver_later_reaches_the_transport
    NotifierMailer.welcome.deliver_later

    assert_equal 1, @transport.requests.length
    assert_equal ['customer@example.com'], @transport.last_payload['to']
  end

  def test_arguments_survive_the_job_serialisation
    NotifierMailer.welcome(
      to: 'queued@example.com',
      'X-Posthaste-Idempotency-Key' => 'welcome-42'
    ).deliver_later

    payload = @transport.last_payload
    assert_equal ['queued@example.com'], payload['to']
    assert_equal 'welcome-42', payload['idempotencyKey'],
                 'the control headers have to survive ActiveJob, or a queued send silently ' \
                 'loses its idempotency key — which is how a retried job sends twice'
  end
end
