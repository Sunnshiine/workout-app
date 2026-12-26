# shellcheck shell=bash disable=SC2016
# Sourced by test-sim.sh, verify.sh, and check-each-commit.sh. Sets lean_build_settings to the
# xcodebuild build settings that skip work no lane tool uses. The macros are single-quoted so Xcode
# expands them per target; package targets keep the settings, and so the products, they had.
#
# No lane tool reads the index store, and writing one into a fresh DerivedData costs a first build CPU.
# WorkoutTrackerTests compiles in 6 batch jobs, not one per core: each job pays again to type-check its
# first Swift Testing macro expansion, whatever else it holds. docs/TESTING.md has the numbers.
lean_build_settings=(
  'COMPILER_INDEX_STORE_ENABLE=$(WORKOUT_INDEX_STORE_$(PROJECT_NAME:c99extidentifier):default=Default)'
  WORKOUT_INDEX_STORE_WorkoutTracker=NO
  'OTHER_SWIFT_FLAGS=$(inherited) $(WORKOUT_SWIFT_FLAGS_$(TARGET_NAME:c99extidentifier))'
  'WORKOUT_SWIFT_FLAGS_WorkoutTrackerTests=-driver-batch-count 6'
)
