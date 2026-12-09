require_relative '../test_helper'

class SecretStoreTest < ActiveSupport::TestCase
  def test_encrypt_decrypt_roundtrip
    ciphertext = RedmineTgChat::SecretStore.encrypt('telegram-secret')

    assert ciphertext.present?
    assert_equal 'telegram-secret', RedmineTgChat::SecretStore.decrypt(ciphertext)
  end

  def test_blank_plaintext_returns_blank_and_blank_ciphertext_returns_nil
    assert_equal '', RedmineTgChat::SecretStore.encrypt('')
    assert_nil RedmineTgChat::SecretStore.decrypt('')
  end

  def test_tampered_ciphertext_returns_nil
    ciphertext = RedmineTgChat::SecretStore.encrypt('telegram-secret')
    tampered = "#{ciphertext}tampered"

    assert_nil RedmineTgChat::SecretStore.decrypt(tampered)
  end

  def test_masked_reports_encrypted_value_presence
    assert_not RedmineTgChat::SecretStore.masked?('')
    assert RedmineTgChat::SecretStore.masked?('encrypted')
  end
end
