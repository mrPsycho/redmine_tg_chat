module RedmineTgChat
  module SecretStore
    module_function

    def encrypt(plaintext)
      return '' if plaintext.blank?

      encryptor.encrypt_and_sign(plaintext.to_s)
    end

    def decrypt(ciphertext)
      return nil if ciphertext.blank?

      encryptor.decrypt_and_verify(ciphertext)
    rescue StandardError
      nil
    end

    def masked?(ciphertext)
      ciphertext.present?
    end

    def encryptor
      key = ActiveSupport::KeyGenerator
             .new(Rails.application.secret_key_base)
             .generate_key('redmine_tg_chat_secret_v1', 32)

      ActiveSupport::MessageEncryptor.new(key, cipher: 'aes-256-gcm')
    end
    private_class_method :encryptor
  end
end
