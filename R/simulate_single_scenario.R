simulate_single_scenario <- function(
  household,
  portfolio,
  scenario_id    = "default",
  current_date   = get_current_date(),
  random_returns = FALSE,
  seed           = NULL,
  debug          = FALSE,
  ...
) {
  income <- spending <- total_income <- nondiscretionary_spending <-
    consumption_impatience_preference <- index <-
    smooth_consumption_preference <- survival_prob <- time_value_discount <-
    discretionary_spending_utility <- total_spending <-
    savings <- saving_rate <- NULL

  current_date <- lubridate::as_date(current_date)

  # OPTIMIZATION: Extract n_assets directly from names (clearer than NROW(portfolio))
  asset_names <- portfolio$name
  n_assets <- length(asset_names)

  timeline <- generate_household_timeline(
    household    = household,
    current_date = current_date
  )

  income_streams <- generate_cashflow_streams(
    timeline = timeline,
    triggers = household$expected_income
  )

  spending_streams <- generate_cashflow_streams(
    timeline = timeline,
    triggers = household$expected_spending
  )

  # Precompute row sums outside loop - cheap vector operations
  total_income_vec <- rowSums(income_streams)
  nondiscretionary_spending_vec <- rowSums(spending_streams)

  scenario <- timeline |>
    dplyr::mutate(
      income = income_streams,
      total_income = total_income_vec,
      spending = spending_streams,
      nondiscretionary_spending = nondiscretionary_spending_vec
    )

  n_rows <- NROW(scenario)
  fraction_in_taxable_accounts <- sum(portfolio$accounts$taxable) / sum(portfolio$accounts)
  financial_wealth <- sum(portfolio$accounts)

  weights <- list()
  if (financial_wealth > 0) {
    weights$taxable <- portfolio$accounts$taxable / financial_wealth
    weights$taxadvantaged <- portfolio$accounts$taxadvantaged / financial_wealth
    weights$financial_wealth <- weights$taxable + weights$taxadvantaged
  } else {
    # FIX: Use n_assets instead of NROW(portfolio) for correct vector length
    weights$taxable <- rep(0, n_assets)
    weights$taxadvantaged <- rep(0, n_assets)
    weights$financial_wealth <- rep(0, n_assets)
  }


  human_capital_discount_rate <- calc_portfolio_expected_return(
    weights = portfolio$weights$human_capital,
    returns = portfolio$expected_return
  )

  liabilities_discount_rate <- calc_portfolio_expected_return(
    weights = portfolio$weights$liabilities,
    returns = portfolio$expected_return
  )

  #  Precompute entire returns matrix (n_rows x n_assets) outside loop
  if (random_returns) {
    # Direct conversion to matrix for efficiency
    returns_mat <- data.matrix(
      generate_random_returns(
        portfolio = portfolio,
        n         = n_rows,
        seed      = seed
      )
    )
  } else {
    # Build matrix directly - no transpose, no as.numeric, set dimnames in constructor
    returns_mat <- matrix(
      portfolio$expected_return,
      nrow     = n_rows,
      ncol     = n_assets,
      byrow    = TRUE,
      dimnames = list(NULL, asset_names)
    )
  }

  # Precompute human capital & liabilities vectors outside loop
  human_capital_vec <- calc_present_value(
    cashflow      = total_income_vec,
    discount_rate = human_capital_discount_rate
  )

  liabilities_vec <- calc_present_value(
    cashflow      = nondiscretionary_spending_vec,
    discount_rate = liabilities_discount_rate
  )

  scenario <- scenario |>
    dplyr::mutate(
      human_capital = human_capital_vec,
      liabilities = liabilities_vec,
      portfolio = dplyr::tibble(
        allocation = rep(list(NA_real_), n_rows),
        returns    = dplyr::as_tibble(returns_mat)
      ),
      financial_wealth = NA_real_,
      net_worth = NA_real_,
      discretionary_spending = NA_real_,
      total_spending = NA_real_,
      financial_wealth_end = NA_real_,
      risk_tolerance = household$risk_tolerance,
      smooth_consumption_preference =
        household$smooth_consumption_preference,
      consumption_impatience_preference =
        household$consumption_impatience_preference
    )

  household_survival <- household$calc_survival(current_date = current_date)
  household_min_age <- household$get_min_age(current_date = current_date)
  max_age <- household_min_age + max(scenario$index)
  gompertz_mode <- household_survival$mode
  gompertz_dispersion <- household_survival$dispersion

  # Pre-allocate numeric vectors - avoid tibble writes in loop
  financial_wealth_vec <- rep(NA_real_, n_rows)
  financial_wealth_end_vec <- rep(NA_real_, n_rows)
  net_worth_vec <- rep(NA_real_, n_rows)
  discretionary_spending_vec <- rep(NA_real_, n_rows)
  total_spending_vec <- rep(NA_real_, n_rows)

  # Pre-allocate allocation matrices (n_rows x n_assets) - avoid nested list writes
  alloc_taxable_mat <- matrix(NA_real_, nrow = n_rows, ncol = n_assets)
  alloc_taxadv_mat <- matrix(NA_real_, nrow = n_rows, ncol = n_assets)
  alloc_total_mat <- matrix(NA_real_, nrow = n_rows, ncol = n_assets)

  colnames(alloc_total_mat) <- asset_names
  colnames(alloc_taxable_mat) <- asset_names
  colnames(alloc_taxadv_mat) <- asset_names

  financial_wealth_vec[1] <- financial_wealth

  # Extract all repeated lookups BEFORE loop to avoid tibble column access overhead
  risk_tolerance_scalar <- scenario$risk_tolerance[1] # Same for all rows
  consumption_impatience_scalar <- scenario$consumption_impatience_preference[1]
  smooth_consumption_scalar <- scenario$smooth_consumption_preference[1]
  index_vec <- scenario$index

  # Cache portfolio/household params to avoid repeated list lookups
  portfolio_hc_weights <- portfolio$weights$human_capital
  portfolio_liab_weights <- portfolio$weights$liabilities
  portfolio_expected_return <- portfolio$expected_return
  portfolio_std_dev <- portfolio$standard_deviation
  portfolio_effective_tax <- portfolio$aftertax$effective_tax_rate
  portfolio_correlations <- portfolio$correlations
  household_risk_tolerance <- household$risk_tolerance

  # MAIN LOOP: All operations now use pre-allocated vectors/matrices and cached values
  for (i in seq_len(n_rows)) {
    if (debug) cli::cli_alert("Index year: {i}/{n_rows}.")

    current_fw <- financial_wealth_vec[i]

    if (i == 1) {
      alloc_taxable_mat[1, ] <- weights$taxable
      alloc_taxadv_mat[1, ] <- weights$taxadvantaged
      alloc_total_mat[1, ] <- weights$financial_wealth
      initial_allocation <- c(alloc_taxable_mat[1, ], alloc_taxadv_mat[1, ])
    } else {
      initial_allocation <- c(alloc_taxable_mat[i - 1, ], alloc_taxadv_mat[i - 1, ])
    }

    net_worth_vec[i] <- current_fw + human_capital_vec[i] - liabilities_vec[i]

    # Use cached scalars instead of scenario column lookups
    discretionary_spending <- calc_discretionary_spending(
      allocations_taxable = weights$taxable,
      allocations_taxadvantaged = weights$taxadvantaged,
      human_capital_weights = portfolio_hc_weights,
      liabilities_weights = portfolio_liab_weights,
      expected_returns = portfolio_expected_return,
      standard_deviations = portfolio_std_dev,
      effective_tax_rates = portfolio_effective_tax,
      correlations = portfolio_correlations,
      financial_wealth = current_fw,
      human_capital = human_capital_vec[i],
      liabilities = liabilities_vec[i],
      nondiscretionary_consumption = nondiscretionary_spending_vec[i],
      income = total_income_vec[i],
      risk_tolerance = risk_tolerance_scalar,
      consumption_impatience_preference = consumption_impatience_scalar,
      smooth_consumption_preference = smooth_consumption_scalar,
      current_age = household_min_age + index_vec[i],
      max_age = max_age,
      gompertz_mode = gompertz_mode,
      gompertz_dispersion = gompertz_dispersion,
      life_insurance_premium = 0
    )

    if (is.infinite(discretionary_spending)) {
      discretionary_spending <- net_worth_vec[i]
    }

    discretionary_spending_vec[i] <- discretionary_spending
    total_spending_vec[i] <- discretionary_spending + nondiscretionary_spending_vec[i]

    financial_wealth_end <- current_fw + total_income_vec[i] - total_spending_vec[i]

    # Use cached portfolio params
    optimal_joint_networth_portfolio <- tryCatch(
      calc_optimal_portfolio(
        risk_tolerance               = household_risk_tolerance,
        expected_returns             = portfolio_expected_return,
        standard_deviations          = portfolio_std_dev,
        correlations                 = portfolio_correlations,
        effective_tax_rates          = portfolio_effective_tax,
        in_taxable_accounts          = fraction_in_taxable_accounts,
        financial_wealth             = current_fw,
        human_capital                = human_capital_vec[i],
        liabilities                  = liabilities_vec[i],
        nondiscretionary_consumption = nondiscretionary_spending_vec[i],
        discretionary_consumption    = discretionary_spending_vec[i],
        income                       = total_income_vec[i],
        life_insurance_premium       = 0,
        human_capital_weights        = portfolio_hc_weights,
        liabilities_weights          = portfolio_liab_weights,
        asset_names                  = asset_names,
        initial_allocation           = initial_allocation,
        ...
      ),
      error = function(e) NULL
    )

    if (!is.null(optimal_joint_networth_portfolio) &&
        !is.null(optimal_joint_networth_portfolio$allocations$total) &&
        i < n_rows) {
      alloc_tbl <- optimal_joint_networth_portfolio$allocations |>
        dplyr::rename("asset" = "asset_class")
      # Write directly to pre-allocated matrices instead of nested tibble lists
      alloc_taxable_mat[i, ] <- alloc_tbl$taxable
      alloc_taxadv_mat[i, ] <- alloc_tbl$taxadvantaged
      alloc_total_mat[i, ] <- alloc_tbl$total
    } else if (i > 1) {
      alloc_taxable_mat[i, ] <- alloc_taxable_mat[i - 1, ]
      alloc_taxadv_mat[i, ] <- alloc_taxadv_mat[i - 1, ]
      alloc_total_mat[i, ] <- alloc_total_mat[i - 1, ]
    } else {
      alloc_taxable_mat[i, ] <- weights$taxable
      alloc_taxadv_mat[i, ] <- weights$taxadvantaged
      alloc_total_mat[i, ] <- weights$financial_wealth
    }

    #  Direct matrix row access (no as.numeric conversion needed)
    returns_row <- returns_mat[i, ]
    financial_wealth_end_vec[i] <- sum(
      rep(financial_wealth_end, n_assets) *
        alloc_total_mat[i, ] *
        (1 + returns_row)
    )

    if (i < n_rows) financial_wealth_vec[i + 1] <- financial_wealth_end_vec[i]
  }

  # Single mutate to assign all pre-computed vectors at once
  scenario <- scenario |>
    dplyr::mutate(
      financial_wealth       = financial_wealth_vec,
      net_worth              = net_worth_vec,
      discretionary_spending = discretionary_spending_vec,
      total_spending         = total_spending_vec,
      financial_wealth_end   = financial_wealth_end_vec
    )

  # convert allocation matrices into list of tibbles to match original nested structure
  allocation_list <- lapply(seq_len(n_rows), function(i) {
    data.frame(
      asset = asset_names,
      taxable = unname(alloc_taxable_mat[i, ]),
      taxadvantaged = unname(alloc_taxadv_mat[i, ]),
      total = unname(alloc_total_mat[i, ]),
      stringsAsFactors = FALSE
    ) |> tibble::as_tibble()
  })

  scenario$portfolio$allocation <- allocation_list

  scenario |>
    dplyr::mutate(
      time_value_discount =
        1 / ((1 + consumption_impatience_preference)^(index - 0)),
      discretionary_spending_utility =
        calc_utility(
          x         = discretionary_spending,
          parameter = smooth_consumption_preference
        ),
      discretionary_spending_utility_weighted =
        survival_prob * time_value_discount * discretionary_spending_utility,
      scenario_id = scenario_id,
      savings = dplyr::if_else(
        total_income > 0 & total_spending > 0,
        total_income - total_spending,
        0
      ),
      savings = dplyr::if_else(savings < 0, 0, savings),
      saving_rate = dplyr::if_else(
        total_income > 0,
        savings / total_income,
        0
      ),
      saving_rate = dplyr::if_else(saving_rate < 0, 0, saving_rate)
    ) |>
    dplyr::select(scenario_id, index, dplyr::everything())
}
