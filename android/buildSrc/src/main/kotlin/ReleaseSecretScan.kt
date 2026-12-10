import org.gradle.api.DefaultTask
import org.gradle.api.GradleException
import org.gradle.api.file.Directory
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.ListProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.Internal
import org.gradle.api.tasks.TaskAction
import org.gradle.process.ExecOperations
import javax.inject.Inject

/** Checks that Python launches, or scans the current release archives when a script is set. */
abstract class ReleaseSecretScan : DefaultTask() {
    @get:Inject
    protected abstract val processes: ExecOperations

    @get:Internal
    abstract val archiveDirectories: ListProperty<Directory>

    @get:Internal
    abstract val scanner: RegularFileProperty

    @get:Internal
    abstract val mapsKey: Property<String>

    @TaskAction
    fun verify() {
        val archives = archiveDirectories.get().flatMap { directory ->
            // Searched below the directory too: AGP keeps intermediate archives in a task-named folder.
            directory.asFile.walkTopDown().filter { it.isFile && (it.extension == "apk" || it.extension == "aab") }.toList()
        }
        try {
            val script = scanner.orNull
            processes.exec {
                executable = "python3"
                if (script == null) {
                    args("--version")
                } else {
                    environment("KOVA_SCAN_MAPS_KEY", mapsKey.get())
                    args(listOf("-I", script.asFile.path, "--remove-on-failure") + archives.map { it.path }.sorted())
                }
            }
        } catch (failure: Exception) {
            val retained = archives.count { it.exists() && !it.delete() }
            val reason = if (scanner.isPresent) "Release archive scan failed." else "A working python3 is required before building a release."
            val cleanup = if (retained > 0) " Could not delete $retained unverified archive(s)." else ""
            throw GradleException(reason + cleanup, failure)
        }
    }
}
