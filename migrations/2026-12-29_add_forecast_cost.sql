-- Budget & Forecast screen: lets someone say what a category will really end up costing.
-- NULL = nobody has said, so the app assumes the budget. Safe to run more than once.
-- Adds one empty column. Changes no existing data.
ALTER TABLE project_budgets ADD COLUMN IF NOT EXISTS forecast_cost NUMERIC(12,2);
NOTIFY pgrst, 'reload schema';
