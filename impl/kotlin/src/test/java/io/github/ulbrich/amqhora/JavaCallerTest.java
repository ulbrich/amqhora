package io.github.ulbrich.amqhora;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.fail;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The library as a Java caller sees it: exceptions are unchecked and can be caught by type. */
class JavaCallerTest {
    @Test
    void formatExceptionIsCatchable() {
        try (Container c = Container.createInMemory()) {
            try {
                c.node(Id.of(UUID.fromString("00000000-0000-0000-0000-000000000007")));
                fail("expected NOT_FOUND");
            } catch (FormatException e) {
                assertEquals("NOT_FOUND", e.getCode());
                assertEquals(Code.NOT_FOUND, e.getFormatCode());
            }
        }
    }

    @Test
    void idConvertsToAndFromUuid() {
        UUID u = UUID.fromString("0123abcd-0000-4000-8000-00000000ffff");
        Id id = Id.of(u);
        assertEquals(u, id.toUuid());
        assertEquals("0123abcd00004000800000000000ffff", id.hex());
    }

    @Test
    void importIsCallableAsImportFrom(@TempDir Path dir) throws IOException {
        Path source = Files.createDirectory(dir.resolve("source"));
        Files.write(source.resolve("a.txt"), "a".getBytes(StandardCharsets.UTF_8));
        try (Container c = Container.createInMemory()) {
            assertEquals(1L, c.importFrom(source, Archive.FOLDER));
            assertEquals("a.txt", c.children(Id.ROOT).get(0).getName());
        }
    }
}
