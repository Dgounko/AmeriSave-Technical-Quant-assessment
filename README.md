# Dev Refactor - Separated Ranking Objects

....SQL\v2\suggestions\v2\dev_refactor\04_ExecuteExample.
sql
runs example SQL code...
it calls on sproc EXEC dbo.spGet_TravelAgentRanking
Which calls dbo.spCalculateAgentRanking (main 'model' and ranking algo,does beyesian smoothing and 
main 'modelling'/ranking...)

Which calls :
vwAgentAssignmentOutcomes (this returns outcomes per agent assignment)

Development / review version of the Astra Luxury Travel agent ranking algorithm.  
All objects live in `DEV\SQL\v2\suggestions\v2\dev_refactor\`.

## Quick Start

Build and run the example in one step with the deploy script:

```sql
:r .\BUILD_DEV.sql
GO
:r .\04_ExecuteExample.sql
GO
```

Or run the PowerShell convenience script:

```powershell
.\run_example.ps1
```

## Objective

For development and review, the final ranking algorithm has been split into
separate, purpose-built SQL objects so each piece can be understood and tested
independently.

## Object Layout

| Order | File | Object | Responsibility |
|-------|------|--------|----------------|
| 1 | `01_BaseView.sql` | `dbo.vwAgentAssignmentOutcomes` | Clean, schema-correct join of `assignment_history` -> `bookings` with outcome flags. |
| 2 | `02_RankingEngine.sql` | `dbo.spCalculateAgentRanking` | **Core ranking algorithm.** Computes per-agent metrics, Bayesian-smoothed context rates, min-max normalization, weighted composite score, and deterministic rank. |
| 3 | `03_WrapperSPROC.sql` | `dbo.spGet_TravelAgentRanking` | Public API. Validates inputs and delegates to `spCalculateAgentRanking`. |

## Running the Objects

Execute the files **in numeric order** in the target database:

```sql
-- 1. Create the base view
:r .\01_BaseView.sql
GO

-- 2. Create the ranking engine
:r .\02_RankingEngine.sql
GO

-- 3. Create the wrapper
:r .\03_WrapperSPROC.sql
GO
```

Or, for convenience, open and run `BUILD_DEV.sql` which concatenates all three
objects in the correct order with `GO` batch separators.

## Calling the Public API

```sql
EXEC dbo.spGet_TravelAgentRanking
    @CustomerName        = 'Rowan Scott',
    @CommunicationMethod = 'Phone Call',
    @LeadSource          = 'Organic',
    @Destination         = 'Mars',
    @LaunchLocation      = 'Dallas-Fort Worth Launch Complex';
```

## Calling the Ranking Engine Directly (for debugging)

```sql
EXEC dbo.spCalculateAgentRanking
    @CustomerName        = 'Rowan Scott',
    @CommunicationMethod = 'Phone Call',
    @LeadSource          = 'Organic',
    @Destination         = 'Mars',
    @LaunchLocation      = 'Dallas-Fort Worth Launch Complex';
```

The engine returns **all** raw and normalized component scores, so you can
trace exactly how each agent's final rank was derived.

## Output Columns from `spCalculateAgentRanking`

| Column | Meaning |
|--------|---------|
| `AgentRank` | 1 = best match, 30 = worst match |
| `AgentID` | Agent identifier |
| `AgentName` | First + Last name |
| `FinalScore` | Weighted composite score in [0,1] |
| `ConversionRaw` | Bayesian-smoothed overall conversion rate |
| `DestinationRaw` | Bayesian-smoothed destination conversion rate |
| `LaunchRaw` | Bayesian-smoothed launch location conversion rate |
| `LeadSourceRaw` | Bayesian-smoothed lead source conversion rate |
| `CommRaw` | Bayesian-smoothed communication method conversion rate |
| `RatingRaw` | Average customer service rating (0-5) |
| `ExperienceRaw` | Years of service |
| `RevenueRaw` | Average confirmed revenue |
| `WorkloadRaw` | Count of recent assignments (last 30 days) |
| `*Normalized` | Min-max normalized [0,1] versions of the raw scores |
| `RecentWorkloadCount` | Same as `WorkloadRaw` (for clarity) |

## Design Notes

- **No CTEs**  - temp tables are used for staging.
- **Main ranking logic is isolated** in `spCalculateAgentRanking`.
- **Wrapper is a thin API**  - input validation + delegation.
- **Base view is reusable** for other reports/analytics.
- **False lint warnings are expected** when files are analyzed in isolation
  because the linter does not see the dependency objects created in prior files.
  Run `BUILD_DEV.sql` or execute files in order against the actual database.

## Verification

After running `BUILD_DEV.sql`, verify with:

```sql
EXEC dbo.spGet_TravelAgentRanking
    @CustomerName        = 'Test Customer',
    @CommunicationMethod = 'Email',
    @LeadSource          = 'Website',
    @Destination         = 'Mars',
    @LaunchLocation      = 'Cape Canaveral';
```

You should see all 30 agents ranked 1-30 with no runtime errors.
