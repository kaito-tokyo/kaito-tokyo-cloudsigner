// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.List;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** Runs CodeSignTool against a shell script that imitates its command line and messages. */
class CodeSignToolTest {

    private static final String PASSWORD = "p@ss word!";
    private static final String TOTP = "c2VjcmV0dG90cA==";

    @TempDir
    Path tmp;

    private Path in;
    private Path out;

    @BeforeEach
    void setUp() throws IOException {
        in = Files.createDirectories(tmp.resolve("in"));
        out = Files.createDirectories(tmp.resolve("out"));
        Files.writeString(in.resolve("app.exe"), "exe");
        Files.writeString(in.resolve("lib.dll"), "dll");
    }

    /** {@code body} runs with $cmd, $in, $out and $file set from the arguments. */
    private CodeSignTool tool(String body, Duration timeout) throws IOException {
        Path script = tmp.resolve("codesigntool.sh");
        Files.writeString(script, """
                cmd="$1"; shift
                for a in "$@"; do
                  case "$a" in
                    -input_dir_path=*) in="${a#*=}" ;;
                    -output_dir_path=*) out="${a#*=}" ;;
                    -input_file_path=*) file="${a#*=}" ;;
                  esac
                done
                echo "Command: $cmd $*"
                """ + body);
        return new CodeSignTool(List.of("/bin/sh", script.toString()), tmp, "user", PASSWORD, "cred", TOTP, timeout);
    }

    private CodeSignTool tool(String body) throws IOException {
        return tool(body, Duration.ofSeconds(30));
    }

    @Test
    void batchSignSucceeds() throws Exception {
        tool("""
                [ "$cmd" = batch_sign ] || exit 1
                for f in "$in"/*; do cp "$f" "$out/"; done
                echo "Batch sign command executed successfully. Output directory for signed files: $out"
                """).batchSign(in, out, "My App");
        assertEquals("exe", Files.readString(out.resolve("app.exe")));
        assertEquals("dll", Files.readString(out.resolve("lib.dll")));
    }

    @Test
    void errorsAreReportedWithSecretsRedacted() throws Exception {
        var e = assertThrows(CodeSignTool.SigningException.class,
                () -> tool("echo 'Error: invalid otp'").batchSign(in, out, null));
        assertTrue(e.output().contains("Error: invalid otp"));
        assertTrue(e.output().contains("-password=[REDACTED]"));
        assertTrue(e.output().contains("-totp_secret=[REDACTED]"));
        assertFalse(e.output().contains(PASSWORD));
        assertFalse(e.output().contains(TOTP));
    }

    @Test
    void successMessageWithoutSignedFilesIsAFailure() {
        assertThrows(CodeSignTool.SigningException.class, () -> tool("""
                cp "$in/app.exe" "$out/"
                echo "Batch sign command executed successfully."
                """).batchSign(in, out, null));
    }

    @Test
    void scanResults() throws Exception {
        assertDoesNotThrow(() -> tool("""
                [ "$cmd" = scan_code ] && [ -f "$file" ] && echo "code object is not a malware. You can proceed signing this code object"
                """).scan(in.resolve("app.exe"), null));
        var malware = assertThrows(CodeSignTool.SigningException.class, () -> tool(
                "echo 'code object is a malware. This code object cannot be signed using eSigner'")
                .scan(in.resolve("app.exe"), null));
        assertEquals("malware detected in app.exe", malware.getMessage());
        assertThrows(CodeSignTool.SigningException.class,
                () -> tool("echo 'Error: something else'").scan(in.resolve("app.exe"), null));
    }

    @Test
    void scanDoesNotSendTheTotpSecret() throws Exception {
        var e = assertThrows(CodeSignTool.SigningException.class, () -> tool("echo nothing").scan(in.resolve("app.exe"), null));
        assertFalse(e.output().contains("-totp_secret"));
    }

    @Test
    void standardInputIsEmpty() throws Exception {
        var e = assertThrows(CodeSignTool.SigningException.class, () -> tool("""
                if read -r line; then echo "got input"; else echo "Error: OTP not provided"; fi
                """).batchSign(in, out, null));
        assertTrue(e.output().contains("Error: OTP not provided"));
    }

    @Test
    void timesOut() {
        var e = assertThrows(CodeSignTool.SigningException.class,
                () -> tool("sleep 10", Duration.ofMillis(300)).batchSign(in, out, null));
        assertTrue(e.getMessage().contains("timed out"));
    }

    @Test
    void findsTheVersionedJar() throws Exception {
        Path home = Files.createDirectories(tmp.resolve("home/jar")).getParent();
        assertThrows(IOException.class, () -> CodeSignTool.findJar(home));
        Files.createFile(home.resolve("jar/code_sign_tool-1.3.2.jar"));
        assertEquals(home.resolve("jar/code_sign_tool-1.3.2.jar"), CodeSignTool.findJar(home));
    }

    @Test
    void buildsTheChildJvmCommand() throws Exception {
        Path home = Files.createDirectories(tmp.resolve("home/jar")).getParent();
        Path jar = Files.createFile(home.resolve("jar/code_sign_tool-1.3.2.jar"));
        List<String> withoutConfig = CodeSignTool.javaCommand("java", home);
        assertEquals("java", withoutConfig.getFirst());
        assertTrue(withoutConfig.containsAll(CodeSignTool.CHILD_JVM_OPTIONS));
        assertEquals(List.of("-jar", jar.toString()), withoutConfig.subList(withoutConfig.size() - 2, withoutConfig.size()));
        assertFalse(withoutConfig.stream().anyMatch(arg -> arg.startsWith("-Dlog4j2.configurationFile=")));

        Path config = Files.createFile(Files.createDirectories(home.resolve("conf")).resolve("log4j2.xml"));
        assertTrue(CodeSignTool.javaCommand("java", home).contains("-Dlog4j2.configurationFile=" + config));
    }
}
