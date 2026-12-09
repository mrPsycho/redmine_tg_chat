module RedmineTgChat
  module SyncContext
    THREAD_KEY = :redmine_tg_chat_suppress_redmine_to_telegram

    def self.suppress_redmine_to_telegram
      previous = Thread.current[THREAD_KEY]
      Thread.current[THREAD_KEY] = true
      yield
    ensure
      Thread.current[THREAD_KEY] = previous
    end

    def self.suppressed?
      Thread.current[THREAD_KEY] == true
    end
  end
end
