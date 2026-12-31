# frozen_string_literal: true

require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test" << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
end

desc "Build the jit_bench gem package"
task :build do
  sh "gem", "build", "jit_bench.gemspec"
end

task default: :test
