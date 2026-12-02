import java.nio.file.Files;
import java.nio.file.Path;
import java.security.Key;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.Signature;
import java.security.cert.Certificate;

class VerifyAndroidKey {
    public static void main(String[] args) throws Exception {
        KeyStore store = KeyStore.getInstance("PKCS12");
        try (var input = Files.newInputStream(Path.of(args[0]))) {
            store.load(input, System.getenv("ANDROID_KEYSTORE_PASSWORD").toCharArray());
        }
        String alias = System.getenv("ANDROID_KEY_ALIAS");
        Key key = store.getKey(alias, System.getenv("ANDROID_KEY_PASSWORD").toCharArray());
        Certificate certificate = store.getCertificate(alias);
        if (!(key instanceof PrivateKey) || certificate == null) {
            throw new IllegalStateException("Missing signing key or certificate");
        }
        byte[] probe = new byte[] {1, 2, 3, 4};
        Signature signer = Signature.getInstance("SHA256withRSA");
        signer.initSign((PrivateKey) key);
        signer.update(probe);
        byte[] signature = signer.sign();
        signer.initVerify(certificate.getPublicKey());
        signer.update(probe);
        if (!signer.verify(signature)) {
            throw new IllegalStateException("Signing key does not match certificate");
        }
        byte[] digest = MessageDigest.getInstance("SHA-256").digest(certificate.getEncoded());
        StringBuilder hex = new StringBuilder(digest.length * 2);
        for (byte b : digest) {
            hex.append(String.format("%02x", b & 0xff));
        }
        System.out.println(hex);
    }
}
