import org.gradle.api.file.Directory
import org.gradle.api.provider.Provider
import org.gradle.api.tasks.Internal
import org.gradle.process.CommandLineArgumentProvider
import java.io.File

/**
 * The scanner's command line for one release output folder: scripts/check_release_secrets.py
 * over every APK and AAB in it, deleting them if the scan fails. Read when the task runs, so it
 * sees the archives the release task has just made. No archive makes the scanner fail.
 */
class ReleaseArchives(
    @get:Internal val script: File,
    @get:Internal val outputs: Provider<Directory>,
) : CommandLineArgumentProvider {
    override fun asArguments(): Iterable<String> {
        val archives = outputs.get().asFile.listFiles { f -> f.extension == "apk" || f.extension == "aab" }
            .orEmpty().map { it.path }.sorted()
        return listOf("-I", script.path, "--remove-on-failure") + archives
    }
}
