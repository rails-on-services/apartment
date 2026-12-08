# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2018_04_15_260934) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "books", force: :cascade do |t|
    t.string "name"
    t.integer "pages"
    t.datetime "published"
  end

  create_table "companies", force: :cascade do |t|
    t.string "database"
    t.boolean "dummy"
  end

  create_table "delayed_jobs", force: :cascade do |t|
    t.integer "attempts", default: 0
    t.datetime "created_at"
    t.datetime "failed_at"
    t.text "handler"
    t.text "last_error"
    t.datetime "locked_at"
    t.string "locked_by"
    t.integer "priority", default: 0
    t.string "queue"
    t.datetime "run_at"
    t.datetime "updated_at"
    t.index ["priority", "run_at"], name: "delayed_jobs_priority"
  end

  create_table "public_tokens", id: :serial, force: :cascade do |t|
    t.string "token"
    t.integer "user_id"
  end

  create_table "users", force: :cascade do |t|
    t.datetime "birthdate"
    t.string "name"
    t.string "sex"
  end
end
