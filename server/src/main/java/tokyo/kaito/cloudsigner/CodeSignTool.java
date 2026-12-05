// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * Runs SSL.com CodeSignTool in a child JVM.
 *
 * <p>CodeSignTool is a command line tool without a library API: it reports errors only as text
 * and always exits with status 0. A child process keeps its static configuration, log4j setup,
 * bundled libraries and standard output away from the server, and results are judged from the
 * messages it prints.
 */
final class CodeSignTool {

    /** CodeSignTool refused or failed; {@link #output()} has the secrets removed. */
    static final class SigningException extends Exception {
        private final String output;

        SigningException(String message, String output) {
            super(message);
            this.output = output;
        }

        String output() {
            return output;
        }
    }

    static final String BATCH_SIGN_SUCCESS = "Batch sign command executed successfully";
    static final String NOT_MALWARE = "code object is not a malware";
    static final String MALWARE = "code object is a malware";

    private static final File NULL_DEVICE = new File("/dev/null");

    private final List<String> javaCommand;
    private final Path home;
    private final String username;
    private final String password;
    private final String credentialId;
    private final String totpSecret;
    private final Duration timeout;

    /**
     * Options for the child JVM, which runs for a few seconds per command: C1 only and the
     * serial collector start fastest, and the heap is capped because the child shares the
     * container's memory with the server and with the files in the in-memory /tmp.
     */
    static final List<String> CHILD_JVM_OPTIONS = List.of(
            "-XX:TieredStopAtLevel=1",
            "-XX:+UseSerialGC",
            "-XX:MaxRAMPercentage=25");

    /** Replaces the log4j2.xml bundled in the jar, which appends to ./logs without limit. */
    static final String LOG4J_CONFIG = "conf/log4j2.xml";

    static List<String> javaCommand(String java, Path home) throws IOException {
        var command = new ArrayList<String>();
        command.add(java);
        command.addAll(CHILD_JVM_OPTIONS);
        Path log4jConfig = home.resolve(LOG4J_CONFIG);
        if (Files.isRegularFile(log4jConfig)) {
            command.add("-Dlog4j2.configurationFile=" + log4jConfig);
        }
        command.add("-jar");
        command.add(findJar(home).toString());
        return command;
    }

    CodeSignTool(List<String> javaCommand, Path home, String username, String password,
            String credentialId, String totpSecret, Duration timeout) {
        this.javaCommand = List.copyOf(javaCommand);
        this.home = home;
        this.username = username;
        this.password = password;
        this.credentialId = credentialId;
        this.totpSecret = totpSecret;
        this.timeout = timeout;
    }

    /** Finds jar/code_sign_tool-*.jar, so that the version lives only in the Dockerfile. */
    static Path findJar(Path home) throws IOException {
        try (var jars = Files.newDirectoryStream(home.resolve("jar"), "code_sign_tool-*.jar")) {
            var found = new ArrayList<Path>();
            jars.forEach(found::add);
            if (found.size() != 1) {
                throw new IOException("expected exactly one code_sign_tool-*.jar in " + home.resolve("jar")
                        + ", found " + found.size());
            }
            return found.getFirst();
        }
    }

    /** Scans one file for malware. Needs no OTP. */
    void scan(Path file, String programName) throws SigningException, IOException, InterruptedException {
        var args = credentials("scan_code");
        args.add("-input_file_path=" + file);
        addProgramName(args, programName);
        String output = run(args);
        if (output.contains(MALWARE)) {
            throw new SigningException("malware detected in " + file.getFileName(), output);
        }
        if (!output.contains(NOT_MALWARE)) {
            throw new SigningException("malware scan did not complete for " + file.getFileName(), output);
        }
    }

    /**
     * Signs every file directly inside {@code inputDir} with a single OTP and writes the signed
     * files, under the same names, to the existing directory {@code outputDir}.
     */
    void batchSign(Path inputDir, Path outputDir, String programName)
            throws SigningException, IOException, InterruptedException {
        var args = credentials("batch_sign");
        args.add("-totp_secret=" + totpSecret);
        args.add("-input_dir_path=" + inputDir);
        args.add("-output_dir_path=" + outputDir);
        addProgramName(args, programName);
        String output = run(args);
        if (!output.contains(BATCH_SIGN_SUCCESS)) {
            throw new SigningException("CodeSignTool did not report success", output);
        }
        try (var inputs = Files.list(inputDir)) {
            for (Path input : (Iterable<Path>) inputs::iterator) {
                if (!Files.isRegularFile(outputDir.resolve(input.getFileName()))) {
                    throw new SigningException("CodeSignTool wrote no signed file for " + input.getFileName(), output);
                }
            }
        }
    }

    private List<String> credentials(String command) {
        var args = new ArrayList<>(javaCommand);
        args.add(command);
        args.add("-username=" + username);
        args.add("-password=" + password);
        args.add("-credential_id=" + credentialId);
        return args;
    }

    private static void addProgramName(List<String> args, String programName) {
        if (programName != null && !programName.isEmpty()) {
            args.add("-program_name=" + programName);
        }
    }

    /** Runs the command and returns its combined output with secrets removed. */
    private String run(List<String> command) throws IOException, InterruptedException, SigningException {
        Path log = Files.createTempFile("codesigntool-", ".log");
        try {
            var builder = new ProcessBuilder(command)
                    .directory(home.toFile())
                    // Without input CodeSignTool fails instead of waiting for an OTP or a yes/no.
                    .redirectInput(NULL_DEVICE)
                    .redirectErrorStream(true)
                    .redirectOutput(log.toFile());
            builder.environment().put("CODE_SIGN_TOOL_PATH", home.toString());
            Process process = builder.start();
            if (!process.waitFor(timeout.toMillis(), TimeUnit.MILLISECONDS)) {
                process.destroyForcibly().waitFor();
                throw new SigningException("CodeSignTool timed out after " + timeout,
                        redact(Files.readString(log, StandardCharsets.UTF_8)));
            }
            return redact(Files.readString(log, StandardCharsets.UTF_8));
        } finally {
            Files.deleteIfExists(log);
        }
    }

    String redact(String text) {
        for (String secret : new String[] {password, totpSecret}) {
            if (secret != null && !secret.isEmpty()) {
                text = text.replace(secret, "[REDACTED]");
            }
        }
        return text;
    }
}
