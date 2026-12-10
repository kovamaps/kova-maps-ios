// Build logic shared by the app's build script, with its own tests: ./gradlew -p buildSrc test
plugins {
    `kotlin-dsl`
}

repositories {
    mavenCentral()
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}
