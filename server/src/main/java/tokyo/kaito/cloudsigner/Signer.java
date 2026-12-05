// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import com.google.cloud.storage.BlobId;
import com.google.cloud.storage.BlobInfo;
import com.google.cloud.storage.Storage;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.locks.ReentrantLock;

/**
 * Signs the files of one request: downloads them from in/{id}/ into one flat folder, scans them,
 * signs them with a single {@code batch_sign} and uploads the results to out/{id}/.
 */
final class Signer {

    static final long TOTP_WINDOW_MILLIS = 30_000;

    private final Storage storage;
    private final String bucket;
    private final CodeSignTool tool;
    private final boolean malwareScan;
    private final ReentrantLock lock = new ReentrantLock();
    private long lastSigningEndedAt = Long.MIN_VALUE;

    Signer(Storage storage, String bucket, CodeSignTool tool, boolean malwareScan) {
        this.storage = storage;
        this.bucket = bucket;
        this.tool = tool;
        this.malwareScan = malwareScan;
    }

    /** Returns the names of the uploaded objects, in the order of the request's files. */
    List<String> sign(SignRequest request)
            throws IOException, CodeSignTool.SigningException, InterruptedException {
        Path work = Files.createTempDirectory("sign-");
        try {
            Path in = Files.createDirectory(work.resolve("in"));
            Path out = Files.createDirectory(work.resolve("out"));
            for (String file : request.files()) {
                String object = "in/" + request.requestId() + "/" + file;
                var blob = storage.get(BlobId.of(bucket, object));
                if (blob == null) {
                    throw new NoSuchFileException("gs://" + bucket + "/" + object);
                }
                blob.downloadTo(in.resolve(SignRequest.baseName(file)));
            }

            lock.lockInterruptibly();
            try {
                if (malwareScan) {
                    for (String file : request.files()) {
                        tool.scan(in.resolve(SignRequest.baseName(file)), request.programName());
                    }
                }
                awaitFreshTotpWindow();
                try {
                    tool.batchSign(in, out, request.programName());
                } finally {
                    lastSigningEndedAt = System.currentTimeMillis();
                }
            } finally {
                lock.unlock();
            }

            var objects = new ArrayList<String>();
            for (String file : request.files()) {
                String object = "out/" + request.requestId() + "/" + file;
                storage.createFrom(
                        BlobInfo.newBuilder(BlobId.of(bucket, object)).setContentType("application/octet-stream").build(),
                        out.resolve(SignRequest.baseName(file)));
                objects.add(object);
            }
            return objects;
        } finally {
            try (var paths = Files.walk(work)) {
                for (Path p : (Iterable<Path>) paths.sorted(Comparator.reverseOrder())::iterator) {
                    Files.deleteIfExists(p);
                }
            }
        }
    }

    /**
     * CodeSignTool derives the OTP from the clock at some moment between its start and its end,
     * so two signings never share a 30-second TOTP window only if the next one starts after the
     * window in which the previous one ended. Whether eSigner rejects a reused code is not
     * documented; waiting costs at most 30 seconds and removes the question.
     */
    private void awaitFreshTotpWindow() throws InterruptedException {
        long readyAt = nextTotpWindow(lastSigningEndedAt);
        long now;
        while ((now = System.currentTimeMillis()) < readyAt) {
            Thread.sleep(readyAt - now);
        }
    }

    /** Start of the TOTP window after the one containing {@code endedAt}; 0 before any signing. */
    static long nextTotpWindow(long endedAt) {
        return endedAt == Long.MIN_VALUE ? 0 : (Math.floorDiv(endedAt, TOTP_WINDOW_MILLIS) + 1) * TOTP_WINDOW_MILLIS;
    }
}
